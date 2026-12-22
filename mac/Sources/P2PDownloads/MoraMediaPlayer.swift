import AppKit
import AVKit
import P2PCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
enum MoraMediaPlayer {
    nonisolated static let extensions: Set<String> = [
        "mp4", "m4v", "mkv", "mov", "webm", "avi", "mpg", "mpeg", "ts", "m2ts", "wmv",
        "rm", "rmvb", "flv", "vob", "mts", "3gp", "asf", "mp3", "m4a", "aac", "wav",
        "flac", "ogg", "opus", "wma", "ape", "aiff"
    ]
    nonisolated static func supports(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    private static let identifier = NSUserInterfaceItemIdentifier("MoraPlaybackWindow")
    private static let playbackModule = Bundle.main.builtInPlugInsURL.flatMap {
        Bundle(url: $0.appendingPathComponent("MoraPlayback.bundle"))
    }
    private static var cloudStream: FrameCloudStream?
    private static var drivePlayback = false
    private static var cloudRequest: UUID?
    private static var renewal: Task<Void, Never>?
    private static let native = SystemPlaybackWindow()
    private static let resume = PlaybackResumeStore()
    private static var activePlaybackModule: NSObject.Type?
    private struct LibraryDrag {
        weak var source: NSView?
        let ticket: String
        let titles: [String]
        let resolve: @MainActor () async throws -> [URL]
    }
    private static var libraryDrag: LibraryDrag?
    private static var dropTask: Task<Void, Never>?
    private static var playbackGeneration = 0
    static var isDraggingFromLibrary: Bool { libraryDrag?.source != nil }
    private static let progressObserver = NotificationCenter.default.addObserver(
        forName: Notification.Name("MoraPlaybackProgress"), object: nil, queue: .main
    ) { notification in
        MainActor.assumeIsolated {
            guard let key = notification.userInfo?["key"] as? String,
                  let seconds = notification.userInfo?["seconds"] as? Double,
                  let completed = notification.userInfo?["completed"] as? Bool else { return }
            resume.record(seconds, for: key, completed: completed)
        }
    }
    private static let closeObserver = NotificationCenter.default.addObserver(
        forName: NSWindow.willCloseNotification, object: nil, queue: .main
    ) { notification in
        MainActor.assumeIsolated {
            if (notification.object as? NSWindow)?.identifier == identifier {
                playbackGeneration &+= 1
                libraryDrag = nil
                stopCloudPlayback()
            }
        }
    }
    private static let queuePickerObserver = NotificationCenter.default.addObserver(
        forName: Notification.Name("MoraPlaybackChooseQueueFiles"), object: nil, queue: .main
    ) { notification in
        MainActor.assumeIsolated {
            guard let window = notification.object as? NSWindow, window.identifier == identifier else { return }
            chooseQueueFiles(in: window, directory: notification.userInfo?["directory"] as? URL)
        }
    }

    static func beginLibraryDrag(from source: NSView, ticket: String, titles: [String],
                                 resolve: @escaping @MainActor () async throws -> [URL]) {
        _ = libraryDropObserver
        libraryDrag = LibraryDrag(source: source, ticket: ticket, titles: titles, resolve: resolve)
    }

    static func endLibraryDrag(from source: NSView, ticket: String? = nil) {
        if libraryDrag?.source === source, ticket == nil || ticket == libraryDrag?.ticket { libraryDrag = nil }
    }

    private static let libraryDropObserver = NotificationCenter.default.addObserver(
        forName: Notification.Name("MoraPlaybackLibraryDrop"), object: nil, queue: .main
    ) { notification in
        MainActor.assumeIsolated {
            guard let window = notification.object as? NSWindow, window.identifier == identifier,
                  let drag = libraryDrag, drag.source != nil,
                  notification.userInfo?["ticket"] as? String == drag.ticket,
                  let append = notification.userInfo?["append"] as? Bool else { return }
            libraryDrag = nil
            receive(drag, in: window, append: append)
        }
    }

    private static func receive(_ drag: LibraryDrag, in window: NSWindow, append: Bool) {
        // Preserve drop order even when resolving a file on a sleeping disk takes time.
        let previous = dropTask, generation = playbackGeneration
        dropTask = Task { [weak window] in
            await previous?.value
            guard let window, generation == playbackGeneration else { return }
            do {
                let urls = try await drag.resolve()
                guard generation == playbackGeneration else { return }
                guard urls.count == drag.titles.count, !urls.isEmpty,
                      urls.allSatisfy({ $0.isFileURL && supports($0) && FileManager.default.isReadableFile(atPath: $0.path) }) else {
                    throw FrameArchive.Failure(detail: "找不到可读取的媒体文件。")
                }
                if append {
                    appendFiles(urls, titles: drag.titles, in: window)
                } else {
                    stopCloudPlayback()
                    present(urls, titles: drag.titles, positionKeys: urls.map(PlaybackResumeStore.fileKey))
                }
            } catch {
                guard generation == playbackGeneration, window.attachedSheet == nil else { return }
                let alert = NSAlert()
                alert.messageText = localization.text("文件位置已变化，请刷新片库")
                await alert.beginSheetModal(for: window)
            }
        }
    }

    static func open(_ urls: [URL], titles: [String] = []) async throws {
        guard !urls.isEmpty else { return }
        guard urls.allSatisfy({ $0.isFileURL && FileManager.default.isReadableFile(atPath: $0.path) }) else {
            throw FrameArchive.Failure(detail: localization.text("找不到可读取的媒体文件。"))
        }
        playbackGeneration &+= 1
        stopCloudPlayback()
        present(urls, titles: titles, positionKeys: urls.map(PlaybackResumeStore.fileKey))
    }

    static func openDrive(_ entries: [FrameCloudDrive.Entry], local: [String: URL],
                          access: FrameCloudDrive.Access?, rangeCache: URL? = nil) async throws {
        let request = UUID()
        cloudRequest = request
        let remote = entries.filter { local[$0.id] == nil }
        var urls = local
        var stream: FrameCloudStream?
        if !remote.isEmpty {
            guard let access else { throw FrameCloudDrive.Failure.disconnected }
            let proxy = try await Task.detached(priority: .userInitiated) {
                try FrameCloudStream.start(entries: remote, bearer: access.accessToken, cache: rangeCache)
            }.value
            guard cloudRequest == request else { proxy.close(); throw CancellationError() }
            stream = proxy
            urls.merge(proxy.urls, uniquingKeysWith: { local, _ in local })
        }
        let playlist = entries.compactMap { urls[$0.id] }
        guard playlist.count == entries.count else { stream?.close(); throw FrameCloudDrive.Failure.itemUnavailable }
        playbackGeneration &+= 1
        stopCloudPlayback()
        drivePlayback = true
        cloudStream = stream
        present(playlist, titles: entries.map(\.name), positionKeys: entries.map { PlaybackResumeStore.key(for: "drive:\($0.id)") })
        guard let stream, let access else { return }
        renewal = Task {
            var delay = max(1, access.expiresAt.timeIntervalSinceNow - 70)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                do {
                    let updated = try await FrameCloudDrive.shared.validAccess()
                    guard !Task.isCancelled else { return }
                    try stream.setBearer(updated.accessToken)
                    delay = max(1, updated.expiresAt.timeIntervalSinceNow - 70)
                } catch {
                    delay = 30
                }
            }
        }
    }

    static func closeCloudPlayback() {
        if drivePlayback { NSApp.windows.first { $0.identifier == identifier }?.close() }
        stopCloudPlayback()
    }

    static func stopCloudPlayback() {
        drivePlayback = false
        cloudRequest = nil
        renewal?.cancel()
        renewal = nil
        cloudStream?.close()
        cloudStream = nil
    }

    private static var localization: L10n {
        L10n(AppLanguage.stored(UserDefaults.standard.string(forKey: "appLanguage")))
    }

    private static func present(_ urls: [URL], titles: [String], positionKeys: [String]) {
        _ = closeObserver
        let language = localization.language.rawValue
        if #available(macOS 15, *), let playbackModule,
           let module = playbackModule.principalClass as? NSObject.Type {
            let selector = NSSelectorFromString("presentMedia:")
            _ = progressObserver
            _ = queuePickerObserver
            checkpointPlaybackProgress()
            var payload: [String: Any] = [
                "urls": urls, "language": language, "titles": titles, "nativePlayback":true, "positionKeys": positionKeys,
                "resumePositions": positionKeys.map { resume.position(for: $0) }
            ]
            if let title = titles.first { payload["title"] = title }
            if module.responds(to: selector),
               let result = module.perform(selector, with: payload as NSDictionary)?.takeUnretainedValue() as? NSNumber,
               result.boolValue {
                activePlaybackModule = module
                return
            }
        }
        native.present(urls, title: titles.first, localization: localization, identifier: identifier)
    }

    static func checkpointPlaybackProgress() {
        let selector = NSSelectorFromString("checkpointProgress")
        if let module = activePlaybackModule, module.responds(to: selector) {
            _ = module.perform(selector)
        }
    }

    private static func chooseQueueFiles(in window: NSWindow, directory: URL?) {
        guard window.attachedSheet == nil, let module = activePlaybackModule else { return }
        let selector = NSSelectorFromString("appendMedia:")
        guard module.responds(to: selector) else { return }
        let panel = NSOpenPanel()
        panel.title = localization.text("添加到播放列表")
        panel.prompt = localization.text("添加")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = extensions.sorted().compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = directory
        panel.beginSheetModal(for: window) { [weak window] response in
            guard response == .OK, let window else { return }
            let urls = panel.urls.filter { supports($0) && FileManager.default.isReadableFile(atPath: $0.path) }
            guard !urls.isEmpty else { return }
            appendFiles(urls, titles: [], in: window)
        }
    }

    private static func appendFiles(_ urls: [URL], titles: [String], in window: NSWindow) {
        let selector = NSSelectorFromString("appendMedia:")
        guard let module = activePlaybackModule, module.responds(to: selector) else { return }
        let keys = urls.map(PlaybackResumeStore.fileKey)
        let payload: NSDictionary = [
            "window": window, "urls": urls, "titles": titles, "nativePlayback":true, "positionKeys": keys,
            "resumePositions": keys.map { resume.position(for: $0) }
        ]
        _ = module.perform(selector, with: payload)
    }
}

/// A native Mora window is also available in downloader-only builds and on macOS 13–14.
@MainActor
private final class SystemPlaybackWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let player = AVQueuePlayer()
    private var itemObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?

    func present(_ urls: [URL], title: String?, localization: L10n, identifier: NSUserInterfaceItemIdentifier) {
        let window = window ?? makeWindow(identifier: identifier)
        self.window = window
        let name = urls.count == 1 ? (title ?? urls[0].lastPathComponent) : nil
        window.title = localization.text("播放器") + (name.map { " · " + $0 } ?? "")
        window.contentView = NSHostingView(rootView: SystemPlayerView(player: player, localization: localization)
            .environment(\.locale, Locale(identifier: localization.language.rawValue)))
        itemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.observeItem(localization) }
        }
        player.removeAllItems()
        for url in urls { player.insert(AVPlayerItem(url: url), after: nil) }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        player.play()
    }

    private func makeWindow(identifier: NSUserInterfaceItemIdentifier) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.identifier = identifier
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 480, height: 300)
        window.collectionBehavior = [.fullScreenPrimary]
        window.delegate = self
        window.center()
        return window
    }

    private func observeItem(_ l: L10n) {
        statusObservation = player.currentItem?.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                guard let self, item === self.player.currentItem, let window = self.window,
                      window.attachedSheet == nil else { return }
                let error = NSAlert()
                error.messageText = l.text("Mora 无法播放此媒体")
                error.informativeText = l.text("请检查媒体格式或网络连接。")
                error.beginSheetModal(for: window)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        itemObservation = nil
        statusObservation = nil
        player.pause()
        player.removeAllItems()
        window = nil
    }
}

private struct SystemPlayerView: NSViewRepresentable {
    let player: AVPlayer
    let localization: L10n

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        if let overlay = view.contentOverlayView {
            context.coordinator.attach(to: overlay, player: player, localization: localization)
        }
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        coordinator.stop()
    }

    @MainActor final class Coordinator: NSObject {
        private let buttons = NSStackView()
        private var observation: NSKeyValueObservation?
        private var preparation: Task<Void, Never>?
        private weak var currentItem: AVPlayerItem?
        private var quarterTurns = 0
        private var mirrored = false
        private var geometry: (track: AVAssetTrack, size: CGSize, orientation: CGAffineTransform, duration: CMTime, frame: CMTime)?

        func attach(to overlay: NSView, player: AVPlayer, localization l: L10n) {
            buttons.orientation = .horizontal
            buttons.spacing = 4
            for (symbol, label, action) in [
                ("rotate.left", "向左旋转 90°", #selector(left)),
                ("rotate.right", "向右旋转 90°", #selector(right)),
                ("arrow.left.and.right.righttriangle.left.righttriangle.right", "水平镜像", #selector(mirror))
            ] {
                let title = l.text(label)
                let button = NSButton(title: title, target: self, action: action)
                if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
                    button.image = image
                    button.imagePosition = .imageOnly
                }
                button.setAccessibilityLabel(title)
                button.toolTip = title
                if action == #selector(mirror) { button.setButtonType(.toggle) }
                buttons.addArrangedSubview(button)
            }
            buttons.isHidden = true
            buttons.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(buttons)
            NSLayoutConstraint.activate([buttons.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 12),
                                         buttons.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 12)])
            observation = player.observe(\.currentItem, options: [.initial, .new]) { [weak self] player, _ in
                Task { @MainActor in self?.prepare(player.currentItem) }
            }
        }

        func stop() {
            observation = nil
            preparation?.cancel()
        }

        private func prepare(_ item: AVPlayerItem?) {
            preparation?.cancel()
            currentItem = item
            geometry = nil
            quarterTurns = 0
            mirrored = false
            (buttons.arrangedSubviews.last as? NSButton)?.state = .off
            buttons.isHidden = true
            guard let item else { return }
            preparation = Task {
                guard let track = try? await item.asset.loadTracks(withMediaType: .video).first,
                      let (size, orientation, frame) = try? await track.load(.naturalSize, .preferredTransform, .minFrameDuration),
                      let duration = try? await item.asset.load(.duration),
                      size.width > 0, size.height > 0, duration.isNumeric, !Task.isCancelled else { return }
                geometry = (track, size, orientation, duration, frame)
                buttons.isHidden = false
            }
        }

        private func rotate(by step: Int) {
            quarterTurns = (quarterTurns + (mirrored ? -step : step) + 4) % 4
            apply()
        }
        @objc private func left() { rotate(by: -1) }
        @objc private func right() { rotate(by: 1) }
        @objc private func mirror() { mirrored.toggle(); apply() }

        private func apply() {
            guard let item = currentItem, let geometry else { return }
            guard quarterTurns != 0 || mirrored else { item.videoComposition = nil; return }
            let rotation = CGAffineTransform(rotationAngle: CGFloat(quarterTurns) * .pi / 2)
            var transform = geometry.orientation.concatenating(rotation)
            if mirrored { transform = transform.concatenating(CGAffineTransform(scaleX: -1, y: 1)) }
            let bounds = CGRect(origin: .zero, size: geometry.size).applying(transform)
            transform = transform.concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))

            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: geometry.track)
            layer.setTransform(transform, at: .zero)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: geometry.duration)
            instruction.layerInstructions = [layer]
            let composition = AVMutableVideoComposition()
            composition.renderSize = CGSize(width: bounds.width.rounded(), height: bounds.height.rounded())
            composition.frameDuration = geometry.frame.isNumeric && geometry.frame.seconds > 0 ? geometry.frame : CMTime(value: 1, timescale: 30)
            composition.sourceTrackIDForFrameTiming = geometry.track.trackID
            composition.instructions = [instruction]
            item.videoComposition = composition
        }
    }
}
