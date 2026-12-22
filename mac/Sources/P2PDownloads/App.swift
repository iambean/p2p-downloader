import AppKit
import SwiftUI
import P2PCore

@main
enum MoraLauncher {
    @MainActor static func main() {
        #if !PLAYERQA
        // An unpacked staging copy must never pick up the running client's defaults or queue.
        guard Bundle.main.bundleURL.standardizedFileURL.path=="/Applications/Mora.app" else {
            NSLog("Mora must be installed in /Applications before opening the main library.")
            exit(78)
        }
        let home=FileManager.default.homeDirectoryForCurrentUser
        let support=home.appendingPathComponent("Library/Application Support")
        let fm=FileManager.default
        if fm.fileExists(atPath:support.appendingPathComponent("FRAME/archive/index.json").path) &&
           !fm.fileExists(atPath:support.appendingPathComponent("Mora/Frame-v2/migration.json").path) {
            let alert=NSAlert()
            alert.messageText="旧版片库尚未准备完成"
            alert.informativeText="请先完成 0.5.3 片库快照的迁移核对。现有片库没有变化。"
            alert.runModal()
            exit(78)
        }
        #endif
        #if PLAYERQA
        UserDefaults.standard.register(defaults:["appLanguage":AppLanguage.chinese.rawValue])
        #endif
        // Rendering a preview must not alter the user's language preference.
        if !CommandLine.arguments.contains("--demo") && !CommandLine.arguments.contains("--render-preview") {
            AppLanguage.prepareSystemDialogs()
        }
        P2PDownloadsApp.main()
    }
}

struct P2PDownloadsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    private var moraWindowName:String {
        Bundle.main.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String ?? "Mora"
    }
    var body: some Scene {
        Window(moraWindowName, id: "downloads") {
            MoraWorkspace(delegate: delegate, model: delegate.model)
        }
        .defaultSize(width: 960, height: 640)
        .defaultLaunchBehavior(.presented)
        .restorationBehavior(.disabled)
        .windowStyle(.hiddenTitleBar)
        .commands {
            MoraSettingsCommands(model: delegate.model) { delegate.showSettings() }
        }
    }
}

private struct MoraSettingsCommands: Commands {
    @ObservedObject var model: AppModel
    let open: () -> Void

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(model.l.text("设置…"), action: open)
                .keyboardShortcut(",", modifiers: .command)
        }
    }
}

private struct MoraWorkspace: View {
    let delegate: AppDelegate
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var librarySession = FrameLibrarySession()

    var body: some View {
        let pendingCount = TaskCounts(model.tasks).unfinished
        Group {
            if delegate.previewDelete {
                DeleteTaskSheet(item: delegate.model.tasks[1], model: delegate.model)
                    .environment(\.moraTheme, .fetch)
            } else if delegate.previewDownloads {
                PanelView(model: model) { delegate.showSettings(.downloads) }
                    .environment(\.moraTheme, .fetch)
            } else {
                ZStack(alignment: .topTrailing) {
                    // Keep the WebKit document mounted underneath the download page.
                    VStack(spacing: 0) {
                        IntegratedLibrary(model:model, session:librarySession, openSettings:{delegate.showSettings($0,expandAI:$1)})
                    }
                    .frame(minWidth: 720, minHeight: 560)
                    .background(MoraStyle.ink)
                    .allowsHitTesting(!model.downloadQueueVisible)
                    .accessibilityHidden(model.downloadQueueVisible)
                    .onDrop(of: DropSources.types, isTargeted: nil) { providers in
                        if model.archiveStatus.frozen {return false}
                        let accepted = model.acceptDrop(providers)
                        if accepted { model.downloadQueueVisible = true }
                        return accepted
                    }

                    if model.downloadQueueVisible {
                        PanelView(model: model) { delegate.showSettings(.downloads) }
                            .environment(\.moraTheme, .fetch)
                            .transition(MoraCornerReveal.transition)
                            .zIndex(1)
                    } else {
                        Button("") {
                            guard !model.archiveStatus.frozen else{return}
                            model.downloadQueueVisible = true; model.showAdd = true
                        }
                            .keyboardShortcut("n", modifiers: .command).hidden().accessibilityHidden(true)
                    }

                }
                .overlay(alignment: .topTrailing) {
                    downloadQueueButton(pendingCount)
                        .disabled(model.archiveStatus.frozen)
                        .opacity(model.archiveStatus.frozen ? 0.4 : 1)
                        .ignoresSafeArea(.container, edges: .top)
                }
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !model.downloadQueueVisible, let notice = model.archiveMigrationNotice {
                HStack(spacing: 8) {
                    Image(systemName: notice.hasPrefix("!") ? "exclamationmark.triangle" : "arrow.triangle.2.circlepath")
                    Text(notice).lineLimit(2)
                    Button("×") { model.archiveMigrationNotice = nil }
                        .buttonStyle(.plain)
                }
                .font(.system(size: 12))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .foregroundStyle(MoraStyle.paper)
                .background(MoraStyle.island.opacity(0.95), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(MoraStyle.rule))
                .padding(.leading, 28).padding(.bottom, 18)
            }
        }
        .onChange(of: model.showAdd) { show in if show { model.downloadQueueVisible = true } }
        .onChange(of: model.pendingYouTubePreview?.id) { source in if source != nil { model.downloadQueueVisible = true } }
        .background(WindowAccess { window in
            delegate.attach(window) { openWindow(id: "downloads") }
        })
    }

    private func downloadQueueButton(_ pendingCount: Int) -> some View {
        let opensFetch = !model.downloadQueueVisible
        return MoraPageSwitch(title: model.l.text(opensFetch ? "打开 Fetch" : "返回 Frame"),
                              opensFetch: opensFetch, pendingCount: pendingCount) {
            let animation: Animation? = reduceMotion ? nil :
                .timingCurve(0.2, 0.65, 0.2, 1, duration: 0.38)
            withAnimation(animation) { model.downloadQueueVisible.toggle() }
        }
    }
}

private struct MoraPageSwitch: View {
    static let size: CGFloat = 70
    let title: String
    let opensFetch: Bool
    let pendingCount: Int
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    private var showsCount: Bool { opensFetch && pendingCount > 0 }
    private var theme: MoraTheme { opensFetch ? .fetch : .frame }

    private var cornerColors: [Color] {
        if opensFetch {
            return hovered
                ? [Color(red: 0.23, green: 0.48, blue: 0.48), Color(red: 0.12, green: 0.29, blue: 0.32)]
                : [Color(red: 0.13, green: 0.32, blue: 0.34), Color(red: 0.08, green: 0.20, blue: 0.24)]
        }
        return hovered
            ? [Color(red: 0.64, green: 0.26, blue: 0.35), Color(red: 0.38, green: 0.16, blue: 0.23)]
            : [Color(red: 0.39, green: 0.18, blue: 0.25), Color(red: 0.25, green: 0.13, blue: 0.19)]
    }

    var body: some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                MoraPageCorner()
                    .fill(LinearGradient(colors: cornerColors, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .shadow(color: theme.accent.opacity(hovered ? 0.38 : 0), radius: 7, x: -2, y: 3)
                    .overlay {
                        MoraPageCorner(outlineOnly: true)
                            .stroke(theme.accent.opacity(hovered ? 1 : 0.68), lineWidth: 1)
                    }
                    .overlay(alignment: .topTrailing) {
                        MoraPageCorner(outlineOnly: true)
                            .stroke(theme.accent.opacity(hovered ? 0.48 : 0.20), lineWidth: 1)
                            .frame(width: Self.size - 6, height: Self.size - 6)
                    }

                Image(systemName: opensFetch ? "arrow.down" : "arrow.up")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(hovered ? theme.paper : theme.accent)
                    .scaleEffect(hovered ? 1.10 : 1)
                    .frame(width: 34, height: 26)
                    .padding(.top, 20)
                    .padding(.trailing, 10)

                if showsCount {
                    Text(String(pendingCount))
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(theme.accent)
                        .padding(.top, 6)
                        .padding(.trailing, 11)
                }
            }
            .frame(width: Self.size, height: Self.size)
            .contentShape(MoraPageCorner())
        }
        .buttonStyle(.plain)
        .onContinuousHover(perform: updateHover)
        .overlay(alignment: .topTrailing) {
            if hovered {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.paper)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(theme.island, in: Capsule())
                    .overlay(Capsule().strokeBorder(theme.accent.opacity(0.52)))
                    .padding(.trailing, 8)
                    .offset(y: Self.size + 6)
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(showsCount ? String(pendingCount) : "")
    }

    private func updateHover(_ phase: HoverPhase) {
        let insideCorner: Bool
        switch phase {
        case .active(let point):
            insideCorner = hypot(Self.size - point.x, point.y) <= Self.size
        case .ended:
            insideCorner = false
        }
        guard insideCorner != hovered else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { hovered = insideCorner }
    }
}

private struct MoraPageCorner: Shape {
    var outlineOnly = false

    func path(in rect: CGRect) -> Path {
        let radius = min(rect.width, rect.height)
        let origin = CGPoint(x: rect.maxX, y: rect.minY)
        let left = CGPoint(x: origin.x - radius, y: origin.y)
        let bottom = CGPoint(x: origin.x, y: origin.y + radius)
        let controlOffset = radius * 0.55228475
        return Path { path in
            path.move(to: outlineOnly ? left : origin)
            if !outlineOnly { path.addLine(to: left) }
            path.addCurve(to: bottom, control1: CGPoint(x: left.x, y: left.y + controlOffset),
                          control2: CGPoint(x: bottom.x - controlOffset, y: bottom.y))
            if !outlineOnly { path.closeSubpath() }
        }
    }
}

private struct MoraCornerReveal: ViewModifier, Animatable {
    var progress: CGFloat
    let returningToFrame: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.mask {
            GeometryReader { geometry in
                let size = geometry.size
                let radius = hypot(size.width, size.height) * min(max(progress, 0), 1)
                let origin = returningToFrame ? CGPoint(x: 0, y: size.height) : CGPoint(x: size.width, y: 0)
                Path { path in
                    if returningToFrame { path.addRect(CGRect(origin: .zero, size: size)) }
                    path.addEllipse(in: CGRect(x: origin.x - radius, y: origin.y - radius,
                                               width: radius * 2, height: radius * 2))
                }
                .fill(.white, style: FillStyle(eoFill: returningToFrame))
            }
            .ignoresSafeArea(.container, edges: .top)
        }
    }

    static var transition: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: Self(progress: 0, returningToFrame: false),
                                 identity: Self(progress: 1, returningToFrame: false)),
            removal: .modifier(active: Self(progress: 1, returningToFrame: true),
                               identity: Self(progress: 0, returningToFrame: true))
        )
    }
}

private struct WindowAccess: NSViewRepresentable {
    let attach: (NSWindow) -> Void
    final class Probe: NSView {
        var attach: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { attach?(window) }
        }
    }
    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.attach = attach
        return probe
    }
    func updateNSView(_ probe: Probe, context: Context) {}
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = AppModel()
    private var archiveMigration: ArchiveMigrationCoordinator?
    private weak var panel: NSWindow?
    private var openPanel: (() -> Void)?
    private weak var verificationWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private let settingsNavigation = MoraSettingsNavigation()
    private var terminationTask: Task<Void, Never>?
    var previewDownloads: Bool {
        model.demo && CommandLine.arguments.contains { $0 == "--render-preview" || $0.hasPrefix("--preview-") }
    }
    var previewDelete: Bool { model.demo && CommandLine.arguments.contains("--preview-delete") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        #if !PLAYERQA
        NSApp.setActivationPolicy(.regular)
        #else
        NSApp.setActivationPolicy(.accessory)
        DispatchQueue.main.asyncAfter(deadline:.now()+1.2) { [weak self] in
            guard let self,self.panel == nil else{return}
            let test=NSWindow(contentRect:NSRect(x:0,y:0,width:1060,height:760),styleMask:[.titled,.closable],backing:.buffered,defer:false)
            test.isReleasedWhenClosed=false
            test.alphaValue=0
            test.ignoresMouseEvents=true
            test.contentView=NSHostingView(rootView:MoraWorkspace(delegate:self,model:self.model))
            self.attach(test,reopen:{})
        }
        #endif
        model.openYouTubeVerificationWindow = { [weak self] in self?.showYouTubeVerificationWindow() }
        model.closeYouTubeVerificationWindow = { [weak self] in self?.verificationWindow?.close() }
        model.frame.onSettings = { [weak self] pane in self?.showSettings(pane) }
        model.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model.demo { return .terminateNow }
        guard terminationTask == nil else { return .terminateLater }
        terminationTask = Task {
            let shouldQuit: Bool
            do {
                try await FrameCommand.closeForQuit()
                shouldQuit = true
            } catch {
                let alert = NSAlert()
                alert.messageText = model.l.text("未能确认本地共享已关闭。")
                alert.informativeText = model.l.text(error.localizedDescription)
                alert.addButton(withTitle: model.l.text("取消退出"))
                alert.addButton(withTitle: model.l.text("仍然退出"))
                shouldQuit = alert.runModal() == .alertSecondButtonReturn
            }
            terminationTask = nil
            sender.reply(toApplicationShouldTerminate: shouldQuit)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        MoraMediaPlayer.checkpointPlaybackProgress()
        MoraMediaPlayer.stopCloudPlayback()
        MoraImagePreview.shared.closeCloudPreview()
        FrameCloudDrive.shared.clearTemporaryImages()
        model.frame.library.shutdown()
    }

    func showSettings(_ pane: MoraSettingsPane? = nil, expandAI: Bool = false) {
        if let pane { settingsNavigation.pane = pane }
        if expandAI { settingsNavigation.showsAI = true }
        settingsNavigation.didOpen()
        let window: NSWindow
        if let settingsWindow {
            window = settingsWindow
        } else {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 440),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.identifier = NSUserInterfaceItemIdentifier("MoraSettings")
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.delegate = self
            window.collectionBehavior = [.moveToActiveSpace]
            window.appearance = NSAppearance(named: .darkAqua)
            let view = MoraSettingsView(model: model, navigation: settingsNavigation) { [weak window] title in
                window?.title = title
            }
            window.contentView = NSHostingView(rootView: view.preferredColorScheme(.dark))
            window.center()
            settingsWindow = window
        }
        window.title = model.l.text("Mora 设置")
        #if !PLAYERQA
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        #else
        window.alphaValue=0;window.ignoresMouseEvents=true;window.orderBack(nil)
        #endif
    }

    private func showYouTubeVerificationWindow() {
        if let window = verificationWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let content = YouTubeVerificationSheet(model: model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "Mora · YouTube"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentMinSize = NSSize(width: 700, height: 560)
        window.contentView = NSHostingView(rootView: content)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        verificationWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender !== verificationWindow || !model.isBusy
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === settingsWindow {
            settingsNavigation.presentation = nil
            return
        }
        guard let window = notification.object as? NSWindow, window === verificationWindow else { return }
        verificationWindow = nil
        window.contentView = nil
        model.verificationWindowClosed()
    }

    func attach(_ panel: NSWindow, reopen: @escaping () -> Void) {
        guard self.panel !== panel else { return }
        self.panel = panel
        self.openPanel = reopen
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(panelClosed), name: NSWindow.willCloseNotification, object: panel)
        center.addObserver(self, selector: #selector(miniaturized), name: NSWindow.didMiniaturizeNotification, object: panel)
        center.addObserver(self, selector: #selector(deminiaturized), name: NSWindow.didDeminiaturizeNotification, object: panel)
        panel.title=Bundle.main.object(forInfoDictionaryKey:"CFBundleDisplayName") as? String ?? "Mora"
        panel.isRestorable=false
        #if PLAYERQA
        panel.alphaValue=0
        panel.ignoresMouseEvents=true
        panel.orderBack(nil)
        Task { await verifyIntegrated(self,model:model,window:panel) }
        #endif
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.contentMinSize = NSSize(width: 720, height: 560)
        panel.appearance = NSAppearance(named: .darkAqua)
        if !model.demo { panel.setFrameAutosaveName("MoraEditorialWindow") }
        panel.backgroundColor = NSColor(srgbRed: 0.141, green: 0.125, blue: 0.153, alpha: 1)
        panel.hasShadow = true
        panel.level = .normal
        panel.collectionBehavior = [.moveToActiveSpace]
        panel.hidesOnDeactivate = false
        if model.demo || !panel.setFrameUsingName("MoraEditorialWindow") { panel.center() }
        model.panelVisible = true
        if let index = CommandLine.arguments.firstIndex(of: "--render-preview"), CommandLine.arguments.count > index + 1 {
            let output = CommandLine.arguments[index + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak panel] in
                guard let self, let panel else { return }
                if self.previewDelete, let content = panel.contentView {
                    panel.contentMinSize = NSSize(width: 1, height: 1)
                    panel.setContentSize(content.fittingSize)
                } else {
                    let compact = CommandLine.arguments.contains("--preview-compact")
                    panel.setContentSize(compact ? NSSize(width: 720, height: 560) : NSSize(width: 960, height: 640))
                }
                self.renderPreview(to: output)
            }
        }
    }

    private func showPanel() {
        guard let panel else { openPanel?(); return }
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        model.panelVisible = true
        model.refresh()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }

    func application(_ sender: NSApplication, open incoming: [URL]) {
        #if !PLAYERQA
        if incoming.contains(where: FrameDriveCompletionPage.isReturnURL) {
            showSettings(.accounts)
        }
        // AppKit can interpret separate CLI option values as files to open.
        // Exclude only our explicit preview/language arguments, never user drops.
        let arguments = CommandLine.arguments
        let optionPaths = ["--language", "--render-preview"].compactMap { option -> String? in
            guard let index = arguments.firstIndex(of: option), arguments.count > index + 1 else { return nil }
            return URL(fileURLWithPath: arguments[index + 1]).standardizedFileURL.path
        }
        let urls = incoming.filter { $0.isFileURL && !optionPaths.contains($0.standardizedFileURL.path) }
        let media = urls.filter(MoraMediaPlayer.supports)
        let downloads = urls.filter { !MoraMediaPlayer.supports($0) }
        let accepted = !downloads.isEmpty && model.acceptDrop(downloads.map { NSItemProvider(object: $0 as NSURL) })
        if accepted { showPanel(); model.downloadQueueVisible = true }
        if !media.isEmpty {
            Task {
                do {
                    try await MoraMediaPlayer.open(media)
                } catch {
                    NSAlert(error: error).runModal()
                }
            }
        }
        #else
        if incoming.contains(where: FrameDriveCompletionPage.isReturnURL) {showSettings(.accounts)}
        return
        #endif
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }
    @objc private func panelClosed(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel else { return }
        NotificationCenter.default.removeObserver(self, name: nil, object: panel)
        self.panel = nil
        model.downloadQueueVisible = false
        model.panelVisible = false
    }
    @objc private func miniaturized(_ notification: Notification) { model.panelVisible = false }
    @objc private func deminiaturized(_ notification: Notification) { model.panelVisible = true; model.refresh() }

    private func renderPreview(to path: String) {
        guard let host = panel?.contentView else { NSApp.terminate(nil); return }
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            if let png = bitmap.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
        NSApp.terminate(nil)
    }
}
