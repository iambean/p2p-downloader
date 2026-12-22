import Darwin
import Foundation
import P2PCore

/// One loopback proxy serves only this playback batch and follows its window lifetime.
final class FrameCloudStream: @unchecked Sendable {
    let urls: [String: URL]
    private let process: Process
    private let input: FileHandle

    static func start(entries: [FrameCloudDrive.Entry], bearer: String, cache: URL?) throws -> FrameCloudStream {
        let l = L10n(AppLanguage.stored(UserDefaults.standard.string(forKey: "appLanguage")))
        let error = FrameArchive.Failure(detail: l.text("无法启动 Frame 云盘播放。"))
        guard let root = FrameArchive.componentRoot(containing: "frame/cloud_stream.py"),
              let python = FrameArchive.pythonPath else { throw error }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: python)
        process.currentDirectoryURL = root
        process.arguments = ["-m", "frame.cloud_stream"]
        var env = ProcessInfo.processInfo.environment
        env["PYTHONPATH"] = root.path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = env
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let writer = input.fileHandleForWriting
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        var routes: [[String: String]] = []
        let prefix = "/" + UUID().uuidString.lowercased()
        for (i, entry) in entries.enumerated() {
            let ext = entry.fileExtension
            let suffix = ext.range(of: #"^[a-zA-Z0-9]{1,16}$"#, options: .regularExpression) == nil ? "" : "." + ext
            routes.append(["path": "\(prefix)/\(i)/media" + suffix, "id": entry.id, "mime": entry.mimeType,
                           "revision": entry.revision, "size": entry.size ?? ""])
        }
        try process.run()
        do {
            struct Start: Encodable {
                let routes: [[String: String]]
                let bearer: String
                let cache: String?
            }
            try send(Start(routes: routes, bearer: bearer, cache: cache?.path), to: writer)
            let ready = output.fileHandleForReading.readData(ofLength: 2)
            try? output.fileHandleForReading.close()
            let port = ready.reduce(0) { ($0 << 8) | Int($1) }
            guard ready.count == 2, port != 0 else { throw error }
            var urls: [String: URL] = [:]
            for route in routes {
                guard let id = route["id"], let path = route["path"], let url = URL(string: "http://127.0.0.1:\(port)" + path) else { throw error }
                urls[id] = url
            }
            return FrameCloudStream(urls: urls, process: process, input: writer)
        } catch {
            try? writer.close()
            try? output.fileHandleForReading.close()
            throw error
        }
    }

    private init(urls: [String: URL], process: Process, input: FileHandle) {
        self.urls = urls
        self.process = process
        self.input = input
    }

    func setBearer(_ token: String) throws {
        guard process.isRunning else { throw CocoaError(.fileWriteUnknown) }
        try Self.send(["bearer": token], to: input)
    }

    func close() { try? input.close() }

    private static func send(_ fields: some Encodable, to handle: FileHandle) throws {
        try handle.write(contentsOf: JSONEncoder().encode(fields) + Data([10]))
    }
}
