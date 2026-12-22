import CryptoKit
import Darwin
import Foundation

/// Folders and cached bytes belong to one signed-in account. Finder names are hints;
/// the DriveFS item ID is the identity, including after renames and name collisions.
public actor DriveLocalStore {
    public struct Item: Sendable {
        public let id: String
        public let url: URL
        public let isDirectory: Bool
        public let size: Int64
        public let modified: Date
        public let isResident: Bool
    }
    public typealias Reference = (id: String, name: String)

    public static func localPlaybackURLs(in items: [String: Item]) -> [String: URL] {
        // File Provider placeholders can pass isReadableFile before any content is present.
        items.compactMapValues { $0.isResident ? $0.url : nil }
    }

    private let mount: URL
    private let cache: URL
    private let fm = FileManager.default
    private var active = true
    private let finderQueue: DispatchQueue
    private var pendingFinderReads = 0
    private var delayedFinderReads = Set<UUID>()
    private var writesSinceTrim = 0
    public static let folderLifetime: TimeInterval = 6 * 3600

    public init?(account: String?, cloudStorage: URL? = nil, cacheRoot: URL? = nil,
                 finderQueue: DispatchQueue = DispatchQueue(label: "Mora.DriveFileProvider", qos: .userInitiated)) {
        self.finderQueue = finderQueue
        guard let email = account?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              email.contains("@"), !email.contains("/"), !email.contains("\0") else { return nil }
        let fm = FileManager.default
        let volumes = cloudStorage ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/CloudStorage")
        mount = volumes.appendingPathComponent("GoogleDrive-" + email, isDirectory: true)
        let caches = cacheRoot ?? fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Mora/Drive-v1")
        cache = caches.appendingPathComponent(Self.hash(email), isDirectory: true)
    }

    private nonisolated static func hash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated func info(_ url: URL) -> Item? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFDIR || kind == S_IFREG else { return nil }
        var buffer = [UInt8](repeating: 0, count: 256)
        for attr in ["com.google.drivefs.item-id#S", "com.google.drivefs.item-id"] {
            let n = getxattr(url.path, attr, &buffer, buffer.count, 0, XATTR_NOFOLLOW)
            guard n > 0, let id = String(bytes: buffer.prefix(n), encoding: .utf8),
                  id.range(of: #"^[A-Za-z0-9_-]{1,256}$"#, options: .regularExpression) != nil else { continue }
            return Item(id: id, url: url, isDirectory: kind == S_IFDIR, size: st.st_size,
                        modified: Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9),
                        isResident: st.st_flags & UInt32(SF_DATALESS) == 0)
        }
        return nil
    }

    private nonisolated func children(_ folder: URL) -> [URL]? {
        try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    }

    private nonisolated func directory(_ trail: [Reference]) -> URL? {
        guard mount.resolvingSymlinksInPath().standardizedFileURL.path == mount.standardizedFileURL.path,
              var folder = ["My Drive", "我的云端硬盘", "我的雲端硬碟"].map({ mount.appendingPathComponent($0) })
                .first(where: { info($0)?.isDirectory == true }) else { return nil }
        for part in trail {
            guard let item = child(part, in: folder), item.isDirectory else { return nil }
            folder = item.url
        }
        return folder
    }

    private nonisolated func child(_ ref: Reference, in folder: URL) -> Item? {
        if !ref.name.isEmpty, ref.name != ".", ref.name != "..", !ref.name.contains("/"), !ref.name.contains("\0"),
           let candidate = info(folder.appendingPathComponent(ref.name)), candidate.id == ref.id { return candidate }
        return children(folder)?.lazy.compactMap { self.info($0) }.first { $0.id == ref.id }
    }

    // File Provider can block a syscall until the user answers the macOS
    // permission prompt. Keep the cache actor and the Drive API fallback available.
    private func fromFinder<T: Sendable>(_ fallback: T, within timeout: Duration,
                                         read: @escaping @Sendable () -> T) async -> T {
        guard active, delayedFinderReads.isEmpty, pendingFinderReads < 4 else { return fallback }
        pendingFinderReads += 1
        let request = UUID()
        let (results, reply) = AsyncStream<T>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            guard !Task.isCancelled else { return }
            delayedFinderReads.insert(request)
            reply.yield(fallback)
            reply.finish()
        }
        finderQueue.async {
            let value = read()
            Task {
                await self.finishFinder(request, deadline: deadline)
                reply.yield(value)
                reply.finish()
            }
        }
        for await result in results { return active ? result : fallback }
        return fallback
    }

    private func finishFinder(_ id: UUID, deadline: Task<Void, Never>) {
        deadline.cancel()
        delayedFinderReads.remove(id)
        pendingFinderReads -= 1
    }

    public func directoryStamp(_ trail: [Reference]) async -> Date? {
        await fromFinder(nil, within: .milliseconds(100)) { self.readStamp(trail) }
    }

    public func list(_ trail: [Reference]) async -> [Item]? {
        await fromFinder(nil, within: .seconds(1)) { self.readList(trail) }
    }

    public func locate(_ refs: [Reference], in trail: [Reference]) async -> [String: Item] {
        await fromFinder([:], within: .seconds(1)) { self.readLocations(refs, in: trail) }
    }

    private nonisolated func readStamp(_ trail: [Reference]) -> Date? {
        guard let dir = directory(trail) else { return nil }
        return try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private nonisolated func readList(_ trail: [Reference]) -> [Item]? {
        guard let folder = directory(trail), let urls = children(folder) else { return nil }
        var items: [Item] = []
        for url in urls {
            // A partially indexed provider folder needs an API listing.
            guard let item = info(url) else { return nil }
            items.append(item)
        }
        return items
    }

    private nonisolated func readLocations(_ refs: [Reference], in trail: [Reference]) -> [String: Item] {
        guard let folder = directory(trail) else { return [:] }
        if refs.count == 1, let ref = refs.first {
            guard let item = child(ref, in: folder), !item.isDirectory, FileManager.default.isReadableFile(atPath: item.url.path) else { return [:] }
            return [ref.id: item]
        }
        let wanted = Set(refs.map(\.id))
        var result: [String: Item] = [:]
        for url in children(folder) ?? [] {
            if let item = info(url), !item.isDirectory, wanted.contains(item.id), FileManager.default.isReadableFile(atPath: url.path) { result[item.id] = item }
        }
        return result
    }

    public func cachedFolder(_ id: String) -> (data: Data, fresh: Bool)? {
        let url = cache.appendingPathComponent("folders/" + Self.hash(id))
        guard active, let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              let data = try? Data(contentsOf: url) else { return nil }
        return (data, Date().timeIntervalSince(date) < Self.folderLifetime)
    }

    public func saveFolder(_ data: Data, id: String) {
        guard active, let dir = makeDir("folders") else { return }
        try? data.write(to: dir.appendingPathComponent(Self.hash(id)), options: .atomic)
    }

    public func blobURL(id: String, revision: String, suffix: String, thumbnail: Bool = false) -> URL? {
        guard active, !revision.isEmpty, let dir = makeDir(thumbnail ? "thumbs" : "files") else { return nil }
        let safeSuffix = suffix.range(of: #"^[A-Za-z0-9]{1,16}$"#, options: .regularExpression) == nil ? "bin" : suffix
        return dir.appendingPathComponent(Self.hash(id + "\n" + revision)).appendingPathExtension(safeSuffix)
    }

    public func rangeCache() -> URL? { active ? makeDir("ranges") : nil }

    private func makeDir(_ name: String) -> URL? {
        let dir = cache.appendingPathComponent(name, isDirectory: true)
        do {
            try fm.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return dir
        } catch { return nil }
    }

    public func saveBlob(_ source: URL, to destination: URL) throws {
        guard active, destination.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == cache.standardizedFileURL.path else { throw CancellationError() }
        if !fm.fileExists(atPath: destination.path) {
            // Move downloads atomically so an interrupted transfer cannot become a cache hit.
            try fm.moveItem(at: source, to: destination)
        }
        trim(destination.deletingLastPathComponent(), budget: 512 * 1024 * 1024, keeping: destination)
    }

    public func saveThumbnail(_ data: Data, to destination: URL) {
        guard active, destination.deletingLastPathComponent().path == cache.appendingPathComponent("thumbs").path else { return }
        try? data.write(to: destination, options: .atomic)
        writesSinceTrim += 1
        if writesSinceTrim >= 32 {
            writesSinceTrim = 0
            trim(destination.deletingLastPathComponent(), budget: 64 * 1024 * 1024, keeping: destination)
        }
    }

    private func trim(_ dir: URL, budget: Int, keeping: URL) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? []
        let records = files.compactMap { url -> (URL, Int, Date)? in
            guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
            return (url, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
        }
        var total = records.reduce(0) { $0 + $1.1 }
        guard total > budget else { return }
        for (url, size, _) in records.sorted(by: { $0.2 < $1.2 }) where total > budget && url != keeping {
            if (try? fm.removeItem(at: url)) != nil { total -= size }
        }
    }

    public func invalidate() {
        active = false
        try? fm.removeItem(at: cache)
    }
}
