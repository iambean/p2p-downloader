import AppKit
import ImageIO
import P2PCore
import UniformTypeIdentifiers

@MainActor
enum FrameImageClipboard {
    private struct Original {
        let data: Data
        let type: UTType
        let tiff: Data?
        let fileURL: URL
        let temporaryDirectory: URL?
    }

    private static var latestRequest = UUID()
    private static var stagedFiles: [NSPasteboard.Name: URL] = [:]

    static func copy(file: URL, suggestedName: String? = nil, to pasteboard: NSPasteboard = .general,
                     validate: @MainActor () throws -> Void = {}) async throws {
        let request = UUID()
        latestRequest = request
        let original = try await Task.detached(priority: .userInitiated) {
            try prepare(file, suggestedName: suggestedName)
        }.value
        do {
            try Task.checkCancellation()
            guard latestRequest == request else { throw CancellationError() }
            try validate()
            let item = NSPasteboardItem()
            item.setString(original.fileURL.absoluteString, forType: .fileURL)
            item.setData(original.data, forType: .init(original.type.identifier))
            if let tiff = original.tiff { item.setData(tiff, forType: .tiff) }
            pasteboard.clearContents()
            guard pasteboard.writeObjects([item]) else { throw failure("无法复制原图。") }
        } catch {
            if let directory = original.temporaryDirectory { try? FileManager.default.removeItem(at: directory) }
            throw error
        }
        if let previous = stagedFiles[pasteboard.name] { try? FileManager.default.removeItem(at: previous) }
        stagedFiles[pasteboard.name] = original.temporaryDirectory
    }

    static func clearStagedFile() {
        latestRequest = UUID()
        for directory in stagedFiles.values { try? FileManager.default.removeItem(at: directory) }
        stagedFiles.removeAll()
    }

    private nonisolated static func prepare(_ file: URL, suggestedName: String?) throws -> Original {
        guard file.isFileURL, let data = try? Data(contentsOf: file),
              let image = NSImage(data: data), image.isValid else { throw failure("无法读取原图。") }
        let sourceType = CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceGetType($0) as String? }
        guard let type = sourceType.flatMap({ UTType($0) }) ?? UTType(filenameExtension: file.pathExtension),
              type.conforms(to: .image) else { throw failure("无法读取原图。") }
        // macOS image editors can request TIFF. Keep the original type as well for animated images and file pastes.
        let tiff = type == .tiff ? nil : image.tiffRepresentation
        var url = file
        var temporaryDirectory: URL?
        if let name = suggestedName, !name.isEmpty, name != ".", name != "..", !name.contains("/"),
           !name.contains("\0"), name.utf8.count <= 255, name != file.lastPathComponent {
            // Drive's cached original has a hashed name. Give file pastes the name shown in the library.
            let fm = FileManager.default
            let directory = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                       appropriateFor: fm.temporaryDirectory, create: true)
            url = directory.appendingPathComponent(name)
            do { try data.write(to: url, options: .atomic) }
            catch { try? fm.removeItem(at: directory); throw error }
            temporaryDirectory = directory
        }
        return Original(data: data, type: type, tiff: tiff, fileURL: url, temporaryDirectory: temporaryDirectory)
    }

    private nonisolated static func failure(_ message: String) -> FrameArchive.Failure {
        let l = L10n(AppLanguage.stored(UserDefaults.standard.string(forKey: "appLanguage")))
        return FrameArchive.Failure(detail: l.text(message))
    }
}
