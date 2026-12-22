import AppKit
import ImageIO
import P2PCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class MoraImagePreview: NSObject, NSWindowDelegate {
    static let shared = MoraImagePreview()

    private var window: NSWindow?
    private var isCloudWindow = false
    private var slideshowModel: MoraImageSlideshowModel?
    private var imageLoadTask: Task<Void, Never>?

    nonisolated static func isImage(_ name: String, mimeType: String = "") -> Bool {
        let suffix = (name as NSString).pathExtension
        return mimeType.lowercased().hasPrefix("image/") || UTType(filenameExtension: suffix)?.conforms(to: .image) == true
    }

    func open(_ file: URL, title: String = "", cloud: Bool = false, suggestedName: String? = nil) throws {
        let l = L10n(AppLanguage.stored(UserDefaults.standard.string(forKey: "appLanguage")))
        guard file.isFileURL, (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: file.path) else {
            throw FrameArchive.Failure(detail: l.text("无法打开图片预览。"))
        }
        let item = SlideshowItem(title: title.isEmpty ? file.deletingPathExtension().lastPathComponent : title,
                                 suggestedName: suggestedName ?? file.lastPathComponent) { file }
        present(title: item.title, cloud: cloud, localization: l, original: item) { NSImage(contentsOf: file) }
    }

    func openCachedCover(_ data: Data, title: String, localization: L10n) {
        present(title: title, cloud: false, localization: localization) { NSImage(data: data) }
    }

    private func present(title: String, cloud: Bool, localization l: L10n,
                         original: SlideshowItem? = nil,
                         load: @escaping @Sendable () -> NSImage?) {
        // Retain the last single-image window's size when switching photos.
        let frame = slideshowModel == nil ? window?.frame : nil
        window?.close()

        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("MoraImagePreview")
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .black
        panel.contentMinSize = NSSize(width: 320, height: 240)
        panel.delegate = self
        let imageView = MoraOriginalImageView(localization: l, original: original)
        panel.contentView = imageView
        if let frame { panel.setFrame(frame, display: false) } else { panel.center() }
        window = panel
        isCloudWindow = cloud
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        imageLoadTask = Task { [weak self, weak panel, weak imageView] in
            let decoded = await Task.detached(priority: .userInitiated) {
                load().map(Self.decodedImage)
            }.value
            guard !Task.isCancelled, let self,
                  self.window === panel, let imageView else { return }
            if let decoded {
                imageView.setImage(decoded.image, pixelSize: decoded.pixelSize)
            } else {
                imageView.setFailure(l.text("无法读取图片"))
            }
        }
    }

    private static nonisolated func decodedImage(_ image: NSImage) -> DecodedImage {
        let representations = image.representations
        let pixelSize = representations.reduce(CGSize.zero) { result, representation in
            let width = CGFloat(max(representation.pixelsWide, 0))
            let height = CGFloat(max(representation.pixelsHigh, 0))
            return CGSize(width: max(result.width, width), height: max(result.height, height))
        }
        let fallback = image.size
        return DecodedImage(image: image,
                            pixelSize: pixelSize.width > 0 && pixelSize.height > 0 ? pixelSize : fallback)
    }

    func openSlideshow(_ files: [URL], titles: [String]) throws {
        let items = files.enumerated().compactMap { index, url -> SlideshowItem? in
            guard url.isFileURL else { return nil }
            let title = titles.indices.contains(index) ? titles[index] : ""
            return SlideshowItem(title: title.isEmpty ? url.lastPathComponent : title,
                                 suggestedName: url.lastPathComponent) { url }
        }
        try openSlides(items, cloud: false)
    }

    func openSlides(_ items: [SlideshowItem], cloud: Bool) throws {
        let l = L10n(AppLanguage.stored(UserDefaults.standard.string(forKey: "appLanguage")))
        guard !items.isEmpty else { throw FrameArchive.Failure(detail: l.text("没有可播放的图片。")) }

        let screen = NSApp.keyWindow?.screen ?? NSScreen.main
        window?.close()
        let screenFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let visibleFrame = screen?.visibleFrame ?? screenFrame
        let windowedFrame = visibleFrame.insetBy(dx: visibleFrame.width * 0.1, dy: visibleFrame.height * 0.1)
        let maxPixels = Int(ceil(max(screenFrame.width, screenFrame.height) * (screen?.backingScaleFactor ?? 1)))
        let model = MoraImageSlideshowModel(items: items, maxPixels: maxPixels, localization: l)
        let panel = MoraSlideshowWindow(contentRect: windowedFrame, styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                                        backing: .buffered, defer: false)
        panel.identifier = NSUserInterfaceItemIdentifier("MoraImageSlideshow")
        panel.title = l.text("幻灯片")
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .black
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.collectionBehavior = [.fullScreenPrimary]
        panel.delegate = self
        panel.model = model
        panel.contentView = NSHostingView(rootView: MoraImageSlideshowView(
            model: model, onClose: { [weak panel] in panel?.close() },
            onCopy: { [weak panel] item in if let panel { self.copyOriginal(item, in: panel) } }
        ))
        panel.setFrame(windowedFrame, display: false)
        window = panel
        isCloudWindow = cloud
        slideshowModel = model
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(panel.contentView)
        panel.toggleFullScreen(nil)
        model.show(0)
    }

    func closeCloudPreview() {
        if isCloudWindow { window?.close() }
    }

    fileprivate func copyOriginal(_ item: SlideshowItem, in panel: NSWindow) {
        Task {
            do {
                let file = try await item.resolve()
                guard self.window === panel, panel.isVisible else { return }
                try await FrameImageClipboard.copy(file: file, suggestedName: item.suggestedName) {
                    guard self.window === panel, panel.isVisible else { throw CancellationError() }
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.window === panel, panel.isVisible else { return }
                NSAlert(error: error).beginSheetModal(for: panel, completionHandler: nil)
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === window else { return }
        imageLoadTask?.cancel()
        imageLoadTask = nil
        slideshowModel?.stop()
        slideshowModel = nil
        isCloudWindow = false
        window?.contentView = nil
        window = nil
    }
}

private struct DecodedImage: @unchecked Sendable {
    let image: NSImage
    let pixelSize: CGSize
}

@MainActor
private final class MoraOriginalImageView: NSView {
    private enum ZoomMode { case fit, original, custom }

    private let localization: L10n
    private let original: SlideshowItem?
    private let scrollView = NSScrollView()
    private let imageView = NSImageView()
    private let progress = NSProgressIndicator()
    private let message = NSTextField(labelWithString: "")
    private var pixelSize = CGSize.zero
    private var zoomMode: ZoomMode = .fit
    private var managedMagnification: CGFloat?

    init(localization: L10n, original: SlideshowItem?) {
        self.localization = localization
        self.original = original
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.allowsMagnification = true
        scrollView.minMagnification = 0.01
        scrollView.maxMagnification = 64
        scrollView.documentView = imageView
        scrollView.setAccessibilityLabel(localization.text("图片预览"))
        addSubview(scrollView)

        imageView.imageScaling = .scaleNone
        imageView.imageAlignment = .alignCenter
        imageView.imageFrameStyle = .none
        imageView.animates = true
        imageView.isEditable = false
        imageView.setAccessibilityRole(.image)
        imageView.setAccessibilityLabel(localization.text("图片"))
        let zoomGesture = NSClickGestureRecognizer(target: self, action: #selector(toggleZoom))
        zoomGesture.numberOfClicksRequired = 2
        scrollView.addGestureRecognizer(zoomGesture)
        NotificationCenter.default.addObserver(self, selector: #selector(didEndLiveMagnify),
                                               name: NSScrollView.didEndLiveMagnifyNotification, object: scrollView)

        progress.style = .spinning
        progress.controlSize = .regular
        progress.startAnimation(nil)
        addSubview(progress)

        message.alignment = .center
        message.textColor = .white.withAlphaComponent(0.78)
        message.isHidden = true
        addSubview(message)
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func setImage(_ image: NSImage, pixelSize: CGSize) {
        self.pixelSize = pixelSize
        image.size = pixelSize
        imageView.image = image
        progress.stopAnimation(nil)
        progress.isHidden = true
        message.isHidden = true
        if original != nil {
            let menu = NSMenu()
            menu.addItem(withTitle: localization.text("复制图片"), action: #selector(copyImage), keyEquivalent: "").target = self
            imageView.menu = menu
        }
        zoomMode = .fit
        managedMagnification = nil
        needsLayout = true
        toolTip = localization.text("双击查看原始像素，再次双击适合窗口")
    }

    @objc private func copyImage() {
        if let original, let window { MoraImagePreview.shared.copyOriginal(original, in: window) }
    }

    func setFailure(_ text: String) {
        progress.stopAnimation(nil)
        progress.isHidden = true
        imageView.menu = nil
        message.stringValue = text
        message.isHidden = false
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        progress.sizeToFit()
        progress.frame.origin = CGPoint(x: (bounds.width - progress.frame.width) / 2,
                                        y: (bounds.height - progress.frame.height) / 2)
        message.frame = CGRect(x: 20, y: (bounds.height - 24) / 2, width: max(0, bounds.width - 40), height: 24)
        guard pixelSize.width > 0, pixelSize.height > 0 else { return }

        let current = scrollView.magnification
        if zoomMode == .fit, let managedMagnification,
           abs(current - managedMagnification) > 0.001 {
            zoomMode = .custom
        }

        let target: CGFloat
        switch zoomMode {
        case .fit:
            let fit = min(bounds.width / pixelSize.width, bounds.height / pixelSize.height)
            target = max(scrollView.minMagnification, min(1, fit))
        case .original:
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
            target = 1 / max(1, scale)
        case .custom:
            target = current
        }
        if zoomMode != .custom, abs(current - target) > 0.001 {
            scrollView.magnification = target
        }
        managedMagnification = target

        let documentViewport = CGSize(width: bounds.width / max(target, 0.01),
                                      height: bounds.height / max(target, 0.01))
        // The clip view scrolls to the document origin. Center the image within
        // the document itself so the spare width or height becomes equal margins.
        imageView.frame = CGRect(origin: .zero, size: CGSize(width: max(documentViewport.width, pixelSize.width),
                                                             height: max(documentViewport.height, pixelSize.height)))
    }

    @objc private func toggleZoom() {
        guard !imageView.isHidden, pixelSize.width > 0, pixelSize.height > 0 else { return }
        zoomMode = zoomMode == .original ? .fit : .original
        managedMagnification = nil
        toolTip = zoomMode == .original
            ? localization.text("双击适合窗口")
            : localization.text("双击查看原始像素")
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    @objc private func didEndLiveMagnify() {
        zoomMode = .custom
        managedMagnification = scrollView.magnification
    }
}

private final class MoraSlideshowWindow: NSWindow {
    weak var model: MoraImageSlideshowModel?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            if event.keyCode == 53 { close(); return }
            if !(firstResponder is NSTextView), event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                switch event.keyCode {
                case 123: model?.show(-1, animate: !event.isARepeat); return
                case 124: model?.show(1, animate: !event.isARepeat); return
                default: break
                }
            }
        }
        super.sendEvent(event)
    }
}

struct SlideshowItem {
    let title: String
    let suggestedName: String
    let resolve: @MainActor () async throws -> URL
}

// Decode at display resolution off the main thread, including EXIF orientation.
private actor SlideshowImageCache {
    private let maxPixels: Int
    private let images = NSCache<NSNumber, CGImage>()

    init(maxPixels: Int) {
        self.maxPixels = maxPixels
        images.countLimit = 3
    }

    func image(for item: SlideshowItem, at index: Int) async -> CGImage? {
        let key = NSNumber(value: index)
        if let image = images.object(forKey: key) { return image }
        guard !Task.isCancelled, let url = try? await item.resolve() else { return nil }
        guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceShouldCacheImmediately: true,
                                         kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        images.setObject(image, forKey: key)
        return image
    }
}

@MainActor
private final class MoraImageSlideshowModel: ObservableObject {
    struct Slide {
        let index: Int
        let animated: Bool
        let image: CGImage
        let item: SlideshowItem
    }

    let localization: L10n
    @Published private(set) var slide: Slide?
    @Published private(set) var duration: TimeInterval = 3
    @Published private(set) var isPlaying = true
    @Published private var failed: Set<Int> = []
    private let items: [SlideshowItem]
    private let cache: SlideshowImageCache
    private var requested = 0
    private var load: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    init(items: [SlideshowItem], maxPixels: Int, localization: L10n) {
        self.items = items
        self.localization = localization
        cache = SlideshowImageCache(maxPixels: maxPixels)
    }

    var total: Int { items.count }
    var hasMultipleImages: Bool { items.count - failed.count > 1 }
    var allImagesFailed: Bool { failed.count == items.count }

    func stop() {
        load?.cancel()
        timer?.cancel()
    }

    func previous() { show(-1) }
    func next() { show(1) }

    func show(_ step: Int, animate: Bool = true) {
        stop()
        guard !allImagesFailed else { return }
        requested = availableIndex(from: requested, by: step)
        load = Task {
            while !Task.isCancelled {
                let item = items[requested]
                let image = await cache.image(for: item, at: requested)
                guard !Task.isCancelled else { return }
                if let image {
                    slide = Slide(index: requested, animated: animate, image: image, item: item)
                    restartTimer()
                    if hasMultipleImages {
                        let next = availableIndex(from: requested, by: 1)
                        _ = await cache.image(for: items[next], at: next)
                    }
                    return
                }
                failed.insert(requested)
                if allImagesFailed { isPlaying = false; return }
                requested = availableIndex(from: requested, by: step < 0 ? -1 : 1)
            }
        }
    }

    private func availableIndex(from index: Int, by step: Int) -> Int {
        var candidate = (index + step + items.count) % items.count
        while failed.contains(candidate) {
            candidate = (candidate + (step < 0 ? -1 : 1) + items.count) % items.count
        }
        return candidate
    }

    func setDuration(_ seconds: TimeInterval) {
        guard seconds > 0, seconds < Double(UInt64.max) / 1_000_000_000, duration != seconds else { return }
        duration = seconds
        restartTimer()
    }

    func togglePlaying() {
        isPlaying.toggle()
        restartTimer()
    }

    private func restartTimer() {
        timer?.cancel()
        guard isPlaying, hasMultipleImages, slide?.index == requested else { return }
        let interval = duration
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            self?.next()
        }
    }
}

@MainActor
private struct MoraImageSlideshowView: View {
    @ObservedObject var model: MoraImageSlideshowModel
    let onClose: () -> Void
    let onCopy: (SlideshowItem) -> Void

    @State private var durationText = "3"
    @State private var controlsVisible = true
    @AppStorage(SlideshowEffect.preferenceKey) private var effect = SlideshowEffect.defaultPreference
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var editingDuration: Bool

    private var l: L10n { model.localization }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .onTapGesture { controlsVisible.toggle() }
                .contentShape(Rectangle())
                .contextMenu {
                    if let slide = model.slide {
                        Button(l.text("复制图片")) { onCopy(slide.item) }
                    }
                }
            if let slide = model.slide {
                SlideshowFrame(image: slide.image, index: slide.index, effect: SlideshowEffect(rawValue: effect),
                               duration: slide.animated && !reduceMotion ? min(0.55, model.duration / 2) : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .zIndex(1)
                    .allowsHitTesting(false)
            } else if model.allImagesFailed {
                VStack(spacing: 12) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 32, weight: .light))
                    Text(l.text("无法读取图片"))
                }
                .foregroundStyle(.white.opacity(0.78))
            } else {
                ProgressView().tint(.white)
            }

            VStack {
                header
                Spacer()
                if controlsVisible { controls }
            }
            .zIndex(2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
        .onAppear { durationText = Self.durationString(model.duration) }
        .onChange(of: model.duration) { value in durationText = Self.durationString(value) }
        .onContinuousHover { _ in controlsVisible = true }
        .onExitCommand(perform: onClose)
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let slide = model.slide {
                Text("\(slide.index + 1) / \(model.total)")
                    .font(.callout.monospacedDigit().weight(.medium))
                    .fixedSize()
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(.black.opacity(0.65), in: Capsule())
                    .accessibilityLabel(l.format("第 %d 张，共 %d 张", slide.index + 1, model.total))
            }
            if controlsVisible {
                Text(model.slide?.item.title ?? l.text("幻灯片"))
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(1).truncationMode(.middle)
                    .shadow(radius: 2)
            }
            Spacer()
            if controlsVisible {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(SlideshowChromeButtonStyle())
                .accessibilityLabel(l.text("关闭"))
                .help(l.text("关闭"))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.top, 16)
    }

    private var controls: some View {
        HStack(spacing: 14) {
            Button(action: model.previous) {
                Label(l.text("上一张"), systemImage: "chevron.left")
            }
            .help(l.text("上一张") + " (←)")
            .disabled(!model.hasMultipleImages)

            Button(action: model.togglePlaying) {
                Label(model.isPlaying ? l.text("暂停") : l.text("播放"), systemImage: model.isPlaying ? "pause.fill" : "play.fill")
            }
            .disabled(!model.hasMultipleImages)

            Button(action: model.next) {
                Label(l.text("下一张"), systemImage: "chevron.right")
            }
            .help(l.text("下一张") + " (→)")
            .disabled(!model.hasMultipleImages)

            Divider().frame(height: 18)

            Picker(l.text("切换效果"), selection: $effect) {
                ForEach(SlideshowEffect.preferences, id: \.self) { option in
                    Text(l.text(option)).tag(option)
                }
            }
            .pickerStyle(.menu)
            .fixedSize()
            .help(l.text("切换效果"))

            Text(l.text("切换间隔"))
            TextField(l.text("秒"), text: $durationText)
                .frame(width: 56)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .accessibilityLabel(l.text("切换间隔"))
                .focused($editingDuration)
                .onSubmit { commitDuration(); editingDuration = false }
                .onChange(of: editingDuration) { focused in if !focused { commitDuration() } }
            Text(l.text("秒"))
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .background(.black.opacity(0.66), in: Capsule())
        .padding(.bottom, 20)
        .buttonStyle(SlideshowChromeButtonStyle())
    }

    private func commitDuration() {
        if let value = Double(durationText.trimmingCharacters(in: .whitespaces)) { model.setDuration(value) }
        durationText = Self.durationString(model.duration)
    }

    private static func durationString(_ value: Double) -> String {
        let text = String(value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }
}

private struct SlideshowChromeButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.white.opacity(configuration.isPressed ? 0.62 : 0.92))
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .background(.white.opacity(configuration.isPressed ? 0.18 : 0.09), in: RoundedRectangle(cornerRadius: 7))
    }
}

