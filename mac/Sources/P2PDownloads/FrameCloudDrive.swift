import AppKit
import Foundation
import QuickLookThumbnailing
import P2PCore
import Security
import UniformTypeIdentifiers

/// Google Drive is a desktop Frame source. The web view receives display data and
/// item IDs. Account credentials and authorized network requests stay native.
@MainActor
final class FrameCloudDrive {
    static let shared = FrameCloudDrive()

    struct Client: Codable, Equatable {
        let id: String
        let secret: String
    }

    struct Access: Codable {
        let accessToken: String
        let refreshToken: String?
        let expiresAt: Date
        let email: String?
    }

    struct Entry: Codable {
        struct Capabilities: Codable { let canDownload: Bool? }

        let id: String
        let name: String
        let mimeType: String
        let size: String?
        let capabilities: Capabilities?
        let trashed: Bool?
        let modifiedTime: String?
        var thumbnailLink: String?
        var hasThumbnail: Bool?
        var version: String?

        var reference: DriveLocalStore.Reference { (id, name) }
        var revision: String { version ?? modifiedTime.map { $0 + "|" + (size ?? "") } ?? "" }
        var fileExtension: String {
            let ext = (name as NSString).pathExtension
            return ext.isEmpty ? (UTType(mimeType: mimeType)?.preferredFilenameExtension ?? "bin") : ext
        }

        static func fromFinder(_ item: DriveLocalStore.Item) -> Entry? {
            let url = item.url
            let mime = item.isDirectory ? "application/vnd.google-apps.folder" :
                (UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream")
            let entry = Entry(id: item.id, name: url.lastPathComponent, mimeType: mime,
                              size: item.isDirectory ? nil : String(item.size), capabilities: nil, trashed: false,
                              modifiedTime: item.modified.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true)),
                              thumbnailLink: nil, hasThumbnail: !item.isDirectory)
            return entry.isFolder || entry.isMedia ? entry : nil
        }


        var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }
        var hasValidID: Bool { id.range(of: #"^[A-Za-z0-9_-]{1,256}$"#, options: .regularExpression) != nil }
        var isImage: Bool { MoraImagePreview.isImage(name, mimeType: mimeType) }
        var isMedia: Bool {
            guard !mimeType.hasPrefix("application/vnd.google-apps."), trashed != true,
                  capabilities?.canDownload != false else { return false }
            return isImage || mimeType.hasPrefix("video/") || mimeType.hasPrefix("audio/") ||
                   MoraMediaPlayer.supports(.init(fileURLWithPath: name))
        }

        var folderInfo: [String: String] { ["id": id, "name": name] }
        var thumbnailURL: URL? {
            guard !isFolder, let thumbnailLink, let url = URL(string: thumbnailLink),
                  DriveThumbnailRedirects.allows(url) else { return nil }
            return url
        }

        var displayInfo: [String: Any] {
            let kind: String
            if isFolder { kind = "folder" }
            else if isImage { kind = "image" }
            else if mimeType.hasPrefix("audio/") || UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .audio) == true {
                kind = "audio"
            } else { kind = "video" }
            var row: [String: Any] = ["id": id, "name": name, "kind": kind]
            if let size, let length = Int64(size) { row["bytes"] = length }
            if let modifiedTime { row["modified"] = modifiedTime }
            if hasThumbnail == true || thumbnailURL != nil { row["has_thumbnail"] = true }
            return row
        }
    }

    private struct FolderSnapshot: Codable {
        let entries: [Entry]
        let finderStamp: Date?
    }

    private struct LoadedFolder {
        let entries: [Entry]
        let offline: Bool
    }

    /// An item keeps the directory it came from. Drive files can be opened from
    /// different parents in one recursive menu, so one shared current path is
    /// not sufficient for Finder/File Provider lookups.
    private struct CloudPlaybackEntry {
        let entry: Entry
        let path: [DriveLocalStore.Reference]
        let orderKey: String

        init(entry: Entry, path: [DriveLocalStore.Reference]) {
            self.entry = entry
            self.path = path
            orderKey = (path.map(\.name) + [entry.name]).joined(separator: "/")
        }
    }

    private struct FolderMenuSnapshot {
        let sessionID: UUID
        let rootID: String
        let play: [CloudPlaybackEntry]
        let slideshow: [CloudPlaybackEntry]
    }

    private struct FilePage: Decodable {
        let files: [Entry]
        let nextPageToken: String?
    }

    private struct TokenReply: Decodable {
        let access_token: String
        let expires_in: Int
        let refresh_token: String?
    }

    private struct AccountInfo: Decodable {
        struct User: Decodable { let emailAddress: String? }
        let user: User?
    }

    private static let profileURL = URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress)")!
    private static let fileFields = "id,name,mimeType,size,capabilities(canDownload),trashed,modifiedTime,version,hasThumbnail"

    enum Failure: LocalizedError {
        case notConfigured, invalidConfiguration, disconnected, authorization, cancelled, timeout, busy, itemUnavailable
        case network(Int)

        var errorDescription: String? {
            let l = L10n(AppLanguage.stored(UserDefaults.standard.string(forKey: "appLanguage")))
            switch self {
            case .notConfigured: return l.text("请先配置 Google Drive 的桌面 OAuth 客户端。")
            case .invalidConfiguration: return l.text("请选择 Google OAuth 桌面应用的客户端 JSON。")
            case .disconnected: return l.text("Google Drive 登录已失效，请重新连接。")
            case .authorization: return l.text("Google Drive 授权未完成，请重试。")
            case .cancelled: return l.text("已取消 Google Drive 登录。")
            case .timeout: return l.text("Google Drive 登录超时，请重试。")
            case .busy: return l.text("Google Drive 正在处理上一项操作。")
            case .itemUnavailable: return l.text("云盘项目已变化，请刷新当前目录。")
            case let .network(code): return l.format("Google Drive 请求失败（HTTP %d）。", code)
            }
        }
    }

    private let storage = FrameDriveStorage()
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        #if PLAYERQA
        config.protocolClasses = [DriveFixture.self]
        #endif
        config.timeoutIntervalForRequest = 30
        return URLSession(configuration: config)
    }()
    private var localStore: DriveLocalStore?
    private var client: Client?
    private var access: Access?
    private var signer: FrameDriveSignIn?
    private var refreshTask: Task<Access, Error>?
    private var loaded = false
    private var needsSignIn = false
    private var listing = false
    private var trail: [Entry] = []
    private var entries: [Entry] = []
    private var temporaryImages: [String: URL] = [:]
    private var sessionID = UUID()
    private var activeFolderMenu: (requestID: String, task: Task<FolderMenuSnapshot, Error>)?
    private var isConnected: Bool { access != nil && !needsSignIn }

    func status() -> [String: Any] {
        loadAccount()
        var result: [String: Any] = [
            "connected": isConnected, "configured": client != nil,
            "reconnect": needsSignIn, "hasSession": access != nil
        ]
        if let email = access?.email { result["email"] = email }
        return result
    }

    func signIn() async throws -> [String: Any] {
        loadAccount()
        guard !listing, signer == nil, access == nil || needsSignIn else { throw Failure.busy }
        guard let client else { throw Failure.notConfigured }
        let auth = FrameDriveSignIn()
        signer = auth
        var outcome = FrameDriveCompletionPage.Outcome.failed
        defer {
            auth.complete(auth.isCancelled ? .cancelled : outcome)
            signer = nil
        }
        let result = try await auth.authorize(clientID: client.id)
        let token = try await exchange([
            "code": result.code, "code_verifier": result.verifier,
            "redirect_uri": result.redirect, "grant_type": "authorization_code"
        ], client: client)
        guard !auth.isCancelled else { throw Failure.cancelled }

        var account = URLRequest(url: Self.profileURL)
        account.setValue("Bearer \(token.access_token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: account)
        guard !auth.isCancelled else { throw Failure.cancelled }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else { throw Failure.network(code) }
        let profile = try JSONDecoder().decode(AccountInfo.self, from: data).user
        let signedIn = Access(accessToken: token.access_token, refreshToken: token.refresh_token,
                              expiresAt: Date().addingTimeInterval(Double(token.expires_in)),
                              email: profile?.emailAddress)
        try storage.save(signedIn)
        MoraMediaPlayer.closeCloudPlayback()
        MoraImagePreview.shared.closeCloudPreview()
        resetFolderSession()
        localStore = newStore(signedIn.email)
        access = signedIn
        needsSignIn = false
        outcome = .connected
        NSApp.activate(ignoringOtherApps: true)
        return status()
    }

    func cancelSignIn() { signer?.cancel() }

    func configure() async throws -> [String: Any] {
        loadAccount()
        guard signer == nil, access == nil else { throw Failure.busy }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.json]
        guard await picker.begin() == .OK, let url = picker.url else { return status() }
        client = try storage.importClient(from: url)
        return status()
    }

    func signOut() async throws -> [String: Any] {
        try storage.clearSession()
        signer?.cancel()
        refreshTask?.cancel()
        access = nil
        needsSignIn = false
        resetFolderSession()
        MoraMediaPlayer.closeCloudPlayback()
        MoraImagePreview.shared.closeCloudPreview()
        let oldStore = localStore
        localStore = nil
        await oldStore?.invalidate()
        return status()
    }

    func folder(_ id: String?, refresh: Bool = false) async throws -> [String: Any] {
        loadAccount()
        // A directory change makes any menu prepared for the old view stale.
        cancelAllFolderMenus()
        guard !listing else { throw Failure.busy }
        listing = true
        defer { listing = false }
        let destination: [Entry]
        if let id {
            if id == "root" { destination = [] }
            else if let index = trail.firstIndex(where: { $0.id == id }) {
                destination = Array(trail.prefix(index + 1))
            } else if let folder = entries.first(where: { $0.id == id && $0.isFolder }) {
                destination = trail + [folder]
            } else { throw Failure.itemUnavailable }
        } else { destination = trail }
        let requestID = sessionID
        try requireSession(requestID)
        let parent = destination.last?.id ?? "root"
        let path = destination.map(\.reference)
        let loaded = try await loadFolderEntries(parent: parent, path: path, refresh: refresh, sessionID: requestID)
        let contents = loaded.entries
        let stale = loaded.offline
        try requireSession(requestID)
        entries = contents
        trail = destination
        return ["items": contents.map(\.displayInfo), "path": destination.map(\.folderInfo),
                "thumbnail_scope": requestID.uuidString, "offline": stale]
    }

    private func loadFolderEntries(parent: String, path: [DriveLocalStore.Reference], refresh: Bool,
                                   sessionID: UUID) async throws -> LoadedFolder {
        try requireSession(sessionID)
        let store = localStore
        let saved = await store?.cachedFolder(parent)
        let stamp = await store?.directoryStamp(path)
        let cached = saved.flatMap { try? JSONDecoder().decode(FolderSnapshot.self, from: $0.data) }
        if !refresh, saved?.fresh == true, let cached, stamp == nil || stamp == cached.finderStamp {
            return LoadedFolder(entries: cached.entries, offline: false)
        }

        let contents: [Entry]
        var stale = false
        if !refresh, let local = await store?.list(path) {
            contents = Self.localContents(local)
        } else {
            do {
                contents = try await self.contents(of: parent, sessionID: sessionID)
            } catch {
                guard Self.canUseOfflineCache(error) else { throw error }
                if let local = await store?.list(path) {
                    contents = Self.localContents(local)
                } else if let cached {
                    contents = cached.entries
                } else {
                    throw error
                }
                stale = true
            }
        }
        try requireSession(sessionID)
        if !stale {
            let snapshot = contents.map { entry -> Entry in
                var copy = entry
                copy.hasThumbnail = entry.hasThumbnail ?? (entry.thumbnailURL != nil)
                copy.thumbnailLink = nil
                return copy
            }
            if let data = try? JSONEncoder().encode(FolderSnapshot(entries: snapshot, finderStamp: stamp)) {
                await store?.saveFolder(data, id: parent)
            }
        }
        return LoadedFolder(entries: contents, offline: stale)
    }

    private static func localContents(_ items: [DriveLocalStore.Item]) -> [Entry] {
        items.compactMap(Entry.fromFinder).sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private static func canUseOfflineCache(_ error: Error) -> Bool {
        if let network = error as? URLError { return network.code != .cancelled }
        if case let Failure.network(code) = error { return code == 429 || code >= 500 }
        return false
    }

    func thumbnails(_ ids: [String]) async -> [String: String] {
        guard isConnected, (1...6).contains(ids.count) else { return [:] }
        let expected = sessionID, wanted = Set(ids), path = trail.map(\.reference)
        let rows = entries.filter { wanted.contains($0.id) && $0.isMedia }
        let local = await localStore?.locate(rows.map(\.reference), in: path) ?? [:]
        let images = await withTaskGroup(of: (String, String?).self) { group in
            for entry in rows {
                group.addTask {
                    (entry.id, try? await self.thumbnail(entry, file: local[entry.id], sessionID: expected))
                }
            }
            var results: [String: String] = [:]
            for await (id, data) in group { results[id] = data }
            return results
        }
        return sessionID == expected && isConnected ? images : [:]
    }

    private func thumbnail(_ entry: Entry, file: DriveLocalStore.Item?, sessionID: UUID) async throws -> String? {
        try requireSession(sessionID)
        let store = localStore
        let revision = file.map { "\($0.modified.timeIntervalSince1970)|\($0.size)" } ?? entry.revision
        let cached = await store?.blobURL(id: entry.id, revision: revision, suffix: "thumb", thumbnail: true)
        if let cached, let data = try? Data(contentsOf: cached) {
            if !data.isEmpty { return String(data: data, encoding: .utf8) }
            if let date = try? cached.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               Date().timeIntervalSince(date) < DriveLocalStore.folderLifetime { return nil }
        }
        var image: String?
        if let file, file.isResident {
            let request = QLThumbnailGenerator.Request(fileAt: file.url, size: CGSize(width: 320, height: 200),
                                                       scale: 1, representationTypes: .thumbnail)
            if let thumb = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request),
               let data = NSBitmapImageRep(cgImage: thumb.cgImage).representation(using: .jpeg, properties: [.compressionFactor: 0.75]) {
                image = "data:image/jpeg;base64," + data.base64EncodedString()
            }
        }
        if image == nil, let link = entry.thumbnailURL {
            // Drive thumbnail links expire separately from the OAuth session.
            image = try? await fetchThumbnail(link, sessionID: sessionID)
        }
        if image == nil {
            struct Link: Decodable { let thumbnailLink: URL? }
            let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(entry.id)?fields=thumbnailLink")!
            let data = try await authorizedData(from: url, sessionID: sessionID)
            if let link = try JSONDecoder().decode(Link.self, from: data).thumbnailLink {
                image = try await fetchThumbnail(link, sessionID: sessionID)
            }
        }
        try requireSession(sessionID)
        if let cached { await store?.saveThumbnail(Data((image ?? "").utf8), to: cached) }
        return image
    }

    private func fetchThumbnail(_ url: URL, sessionID: UUID) async throws -> String {
        guard DriveThumbnailRedirects.allows(url) else { throw Failure.itemUnavailable }
        let token = try await validAccess()
        try requireSession(sessionID)
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("Bearer " + token.accessToken, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request, delegate: DriveThumbnailRedirects())
        guard let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode),
              let mime = response.mimeType, ["image/jpeg","image/png","image/webp"].contains(mime),
              !data.isEmpty, data.count <= 512 * 1024 else { throw Failure.itemUnavailable }
        return "data:\(mime);base64," + data.base64EncodedString()
    }

    func openItem(_ fileID: String) async throws {
        guard let entry = entries.first(where: { $0.id == fileID && $0.isMedia }) else { throw Failure.itemUnavailable }
        try await open([entry], slideshow: false)
    }

    func copyImage(_ fileID: String) async throws {
        guard let entry = entries.first(where: { $0.id == fileID && $0.isImage }) else {
            throw Failure.itemUnavailable
        }
        let expected = sessionID
        try requireSession(expected)
        let path = trail.map(\.reference)
        let local = await localStore?.locate([entry.reference], in: path) ?? [:]
        let url = try await imageURL(entry,
                                     local: DriveLocalStore.localPlaybackURLs(in: local)[entry.id],
                                     sessionID: expected)
        try requireSession(expected)
        try await FrameImageClipboard.copy(file: url, suggestedName: entry.name) {
            try self.requireSession(expected)
        }
    }

    func openBatch(images: Bool, id: String? = nil, requestID: String? = nil) async throws {
        if id == nil && requestID == nil {
            let batch = entries.filter { $0.isMedia && $0.isImage == images }
            guard !batch.isEmpty else { throw Failure.itemUnavailable }
            try await open(batch, slideshow: images)
            return
        }
        guard let menu = activeFolderMenu, menu.requestID == requestID else { throw Failure.itemUnavailable }
        let snapshot = try await menu.task.value
        guard activeFolderMenu?.task == menu.task, snapshot.rootID == id else { throw Failure.itemUnavailable }
        try requireSession(snapshot.sessionID)
        activeFolderMenu = nil
        let batch = images ? snapshot.slideshow : snapshot.play
        guard !batch.isEmpty else { throw Failure.itemUnavailable }
        try await open(batch, slideshow: images)
    }

    func folderMenu(_ id: String?, requestID: String) async throws -> [String: Int] {
        guard !listing, !requestID.isEmpty, let folder = entries.first(where: { $0.id == id && $0.isFolder }) else {
            throw Failure.itemUnavailable
        }
        cancelAllFolderMenus()
        let path = trail.map(\.reference) + [folder.reference]
        let expectedSession = sessionID
        // Retain the task result until dismissal so a click opens precisely the counted files.
        let task = Task { try await prepareFolderMenu(rootID: folder.id, path: path, sessionID: expectedSession) }
        activeFolderMenu = (requestID, task)
        do {
            let snapshot = try await task.value
            guard activeFolderMenu?.task == task else { throw CancellationError() }
            try requireSession(expectedSession)
            return ["play": snapshot.play.count, "slideshow": snapshot.slideshow.count]
        } catch {
            if activeFolderMenu?.task == task { activeFolderMenu = nil }
            throw error
        }
    }

    func cancelFolderMenu(_ requestID: String) {
        if activeFolderMenu?.requestID == requestID { cancelAllFolderMenus() }
    }

    func cancelAllFolderMenus() {
        activeFolderMenu?.task.cancel()
        activeFolderMenu = nil
    }

    private func prepareFolderMenu(rootID: String, path: [DriveLocalStore.Reference], sessionID: UUID) async throws -> FolderMenuSnapshot {
        var pending: [(id: String, path: [DriveLocalStore.Reference])] = [(rootID, path)]
        var cursor = 0
        var seenFolders = Set<String>()
        var seenMedia = Set<String>()
        var play: [CloudPlaybackEntry] = []
        var slideshow: [CloudPlaybackEntry] = []
        while cursor < pending.count {
            try Task.checkCancellation()
            try requireSession(sessionID)
            let parent = pending[cursor]
            cursor += 1
            guard seenFolders.insert(parent.id).inserted else { continue }
            let loaded = try await loadFolderEntries(parent: parent.id, path: parent.path, refresh: false, sessionID: sessionID)
            for entry in loaded.entries {
                try Task.checkCancellation()
                if entry.isFolder {
                    pending.append((entry.id, parent.path + [entry.reference]))
                } else if entry.isMedia, seenMedia.insert(entry.id).inserted {
                    let item = CloudPlaybackEntry(entry: entry, path: parent.path)
                    if entry.isImage { slideshow.append(item) }
                    else { play.append(item) }
                }
            }
        }
        play.sort(by: Self.cloudPlaybackOrder)
        slideshow.sort(by: Self.cloudPlaybackOrder)
        return FolderMenuSnapshot(sessionID: sessionID, rootID: rootID, play: play, slideshow: slideshow)
    }

    private static func cloudPlaybackOrder(_ lhs: CloudPlaybackEntry, _ rhs: CloudPlaybackEntry) -> Bool {
        let order = lhs.orderKey.localizedStandardCompare(rhs.orderKey)
        return order == .orderedAscending || (order == .orderedSame && lhs.entry.id < rhs.entry.id)
    }

    private func open(_ batch: [Entry], slideshow: Bool) async throws {
        let path = trail.map(\.reference)
        try await open(batch.map { CloudPlaybackEntry(entry: $0, path: path) }, slideshow: slideshow)
    }

    private func open(_ batch: [CloudPlaybackEntry], slideshow: Bool) async throws {
        guard !listing else { throw Failure.busy }
        let expected = sessionID
        try requireSession(expected)
        listing = true
        defer { listing = false }
        let localURLs = await localURLs(for: batch)
        try requireSession(expected)
        if slideshow {
            let slides = batch.map { item in
                SlideshowItem(title: item.entry.name, suggestedName: item.entry.name) { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try await self.imageURL(item.entry, local: localURLs[item.entry.id], sessionID: expected)
                }
            }
            try MoraImagePreview.shared.openSlides(slides, cloud: true)
        } else if let image = batch.first, image.entry.isImage {
            let url = try await imageURL(image.entry, local: localURLs[image.entry.id], sessionID: expected)
            try requireSession(expected)
            try MoraImagePreview.shared.open(url, title: image.entry.name, cloud: true, suggestedName: image.entry.name)
        } else {
            let needsStream = localURLs.count < batch.count
            let rangeCache = needsStream ? await localStore?.rangeCache() : nil
            let token: Access?
            if needsStream {
                do { token = try await validAccess() }
                catch {
                    guard rangeCache != nil, Self.canUseOfflineCache(error), let access else { throw error }
                    token = access
                }
            } else { token = nil }
            try requireSession(expected)
            try await MoraMediaPlayer.openDrive(batch.map(\.entry), local: localURLs, access: token, rangeCache: rangeCache)
        }
    }

    private func localURLs(for batch: [CloudPlaybackEntry]) async -> [String: URL] {
        #if PLAYERQA
        if ProcessInfo.processInfo.environment["QA_PORT"] != nil {
            return Dictionary(uniqueKeysWithValues: batch.compactMap { item -> (String,URL)? in
                let file=FrameProfile.root.appendingPathComponent("drive/fixtures/"+item.entry.id+".mp4")
                return FileManager.default.fileExists(atPath:file.path) ? (item.entry.id,file):nil
            })
        }
        #endif
        guard let store = localStore else { return [:] }
        let groups = Dictionary(grouping: batch) { $0.path.last?.id ?? "root" }
        var result: [String: URL] = [:]
        for group in groups.values {
            guard let first = group.first else { continue }
            let local = await store.locate(group.map { $0.entry.reference }, in: first.path)
            result.merge(DriveLocalStore.localPlaybackURLs(in: local)) { _, latest in latest }
        }
        return result
    }

    private func cachedFile(_ entry: Entry) async -> URL? {
        await localStore?.blobURL(id: entry.id, revision: entry.revision, suffix: entry.fileExtension)
    }

    private func imageURL(_ entry: Entry, local: URL?, sessionID: UUID) async throws -> URL {
        try requireSession(sessionID)
        if let local { return local }
        let store = localStore
        let destination = await cachedFile(entry)
        if let destination, FileManager.default.fileExists(atPath: destination.path) { return destination }
        let temporaryKey = entry.id + "|" + entry.revision
        if let previous = temporaryImages[temporaryKey], FileManager.default.fileExists(atPath: previous.path) { return previous }
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(entry.id)?alt=media")!
        let downloaded: URL = try await authorizedResponse(from: url, sessionID: sessionID, discard: {
            try? FileManager.default.removeItem(at: $0)
        }) { request in
            do {
                return try await self.session.download(for: request)
            } catch let error as URLError where Self.connectionClosedDuringDownload(error) {
                try Task.checkCancellation()
                try self.requireSession(sessionID)
                return try await self.session.download(for: request)
            }
        }
        defer { try? FileManager.default.removeItem(at: downloaded) }
        if let store, let destination {
            try await store.saveBlob(downloaded, to: destination)
            try requireSession(sessionID)
            return destination
        }
        // Older sessions may lack an account email. Hold those files only for this session.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Mora-Drive-" + sessionID.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let suffix = entry.fileExtension
        let file = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(
            suffix.range(of: #"^[a-zA-Z0-9]{1,16}$"#, options: .regularExpression) == nil ? "bin" : suffix)
        try FileManager.default.moveItem(at: downloaded, to: file)
        temporaryImages[temporaryKey] = file
        return file
    }

    private static func connectionClosedDuringDownload(_ error: URLError) -> Bool {
        if error.code == .networkConnectionLost { return true }
        // CFNetwork reports a peer closing the TLS connection as a generic TLS failure.
        let streamCode = (error as NSError).userInfo["_kCFStreamErrorCodeKey"] as? Int
        return error.code == .secureConnectionFailed && streamCode == Int(errSSLClosedNoNotify)
    }

    private func contents(of parent: String, sessionID: UUID) async throws -> [Entry] {
        var contents: [Entry] = []
        var seen = Set<String>()
        var pageToken: String?
        repeat {
            var url = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            url.queryItems = [
                URLQueryItem(name: "q", value: "trashed = false and '\(parent)' in parents"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(\(Self.fileFields),thumbnailLink)"),
                URLQueryItem(name: "orderBy", value: "folder,name_natural"),
                URLQueryItem(name: "pageSize", value: "1000")
            ]
            if let pageToken { url.queryItems?.append(URLQueryItem(name: "pageToken", value: pageToken)) }
            let data = try await authorizedData(from: url.url!, sessionID: sessionID)
            let page = try JSONDecoder().decode(FilePage.self, from: data)
            contents.append(contentsOf: page.files.filter {
                $0.hasValidID && ($0.isFolder || $0.isMedia) && seen.insert($0.id).inserted
            })
            pageToken = page.nextPageToken
        } while pageToken != nil
        return contents
    }

    func clearTemporaryImages() {
        temporaryImages.removeAll()
        try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent("Mora-Drive-" + sessionID.uuidString))
    }

    private func resetFolderSession() {
        cancelAllFolderMenus()
        FrameImageClipboard.clearStagedFile()
        clearTemporaryImages()
        sessionID = UUID()
        trail = []
        entries = []
    }

    private func requireSession(_ expected: UUID) throws {
        guard sessionID == expected, access != nil, !needsSignIn else { throw Failure.disconnected }
    }

    private func newStore(_ account:String?) -> DriveLocalStore? {
        #if !PLAYERQA
        return DriveLocalStore(account:account)
        #else
        let home = FrameProfile.root.appendingPathComponent("drive",isDirectory:true)
        return DriveLocalStore(account: account, cloudStorage: home.appendingPathComponent("mirrors"), cacheRoot: home.appendingPathComponent("cache"))
        #endif
    }
    private func loadAccount() {
        guard !loaded else { return }
        loaded = true
        (client, access) = storage.load()
        #if PLAYERQA
        if ProcessInfo.processInfo.environment["QA_PORT"] != nil {
            client=Client(id:"test-only",secret:"")
            access=Access(accessToken:"fixture",refreshToken:nil,expiresAt:Date().addingTimeInterval(3600),email:"qa@example.invalid")
        }
        #endif
        localStore = newStore(access?.email)
    }

    private func authorizedData(from url: URL, sessionID: UUID) async throws -> Data {
        try await authorizedResponse(from: url, sessionID: sessionID) { request in
            try await self.session.data(for: request)
        }
    }

    private func authorizedResponse<Content>(from url: URL, sessionID: UUID,
                                             discard: (Content) -> Void = { _ in },
                                             load: (URLRequest) async throws -> (Content, URLResponse)) async throws -> Content {
        var request = URLRequest(url: url)
        for attempt in 0...1 {
            try requireSession(sessionID)
            let token = try await validAccess(forceRefresh: attempt > 0)
            try requireSession(sessionID)
            request.setValue("Bearer \(token.accessToken)", forHTTPHeaderField: "Authorization")
            let (content, response) = try await load(request)
            do { try requireSession(sessionID) } catch { discard(content); throw error }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code) { return content }
            discard(content)
            if code != 401 { throw Failure.network(code) }
        }
        needsSignIn = true
        throw Failure.disconnected
    }

    func validAccess(forceRefresh: Bool = false) async throws -> Access {
        loadAccount()
        guard let current = access, !needsSignIn else { throw Failure.disconnected }
        if !forceRefresh, current.expiresAt.timeIntervalSinceNow > 75 { return current }
        if let refreshTask { return try await refreshTask.value }
        guard let refresh = current.refreshToken, let client else {
            needsSignIn = true
            throw Failure.disconnected
        }
        let task = Task {
            let token: TokenReply
            do {
                token = try await exchange(["grant_type": "refresh_token", "refresh_token": refresh], client: client)
            } catch Failure.disconnected {
                try Task.checkCancellation()
                needsSignIn = true
                throw Failure.disconnected
            }
            try Task.checkCancellation()
            let next = Access(accessToken: token.access_token, refreshToken: token.refresh_token ?? refresh,
                              expiresAt: Date().addingTimeInterval(Double(token.expires_in)),
                              email: current.email)
            try storage.save(next)
            access = next
            return next
        }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    private func exchange(_ fields: [String: String], client: Client) async throws -> TokenReply {
        var values = fields
        values["client_id"] = client.id
        if !client.secret.isEmpty { values["client_secret"] = client.secret }
        let formCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let form = values.map { key, value in
            "\(key)=\(value.addingPercentEncoding(withAllowedCharacters: formCharacters) ?? "")"
        }.joined(separator: "&")
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form.utf8)
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(code) else {
            // Revoked/expired refresh grants require a new connection.
            if fields["grant_type"] == "refresh_token", [400, 401].contains(code) { throw Failure.disconnected }
            throw Failure.network(code)
        }
        return try JSONDecoder().decode(TokenReply.self, from: data)
    }
}

private final class DriveThumbnailRedirects: NSObject, URLSessionTaskDelegate {
    static func allows(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, let host = url.host?.lowercased() else { return false }
        return host == "drive.google.com" || host == "www.googleapis.com" || host.hasSuffix(".googleusercontent.com")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url.map(Self.allows) == true ? request : nil)
    }
}

private struct FrameDriveStorage {
    private typealias Client = FrameCloudDrive.Client
    private typealias Access = FrameCloudDrive.Access

    private let fm = FileManager.default
    private let migrationKey = "FrameDriveImportedSession"
    private var directory: URL {
        #if !PLAYERQA
        return fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mora/FrameCloud", isDirectory: true)
        #else
        return FrameProfile.root.appendingPathComponent("drive/account",isDirectory:true)
        #endif
    }
    private var credentials: URL { directory.appendingPathComponent("client.json") }
    private var session: URL { directory.appendingPathComponent("session.json") }

    func load() -> (FrameCloudDrive.Client?, FrameCloudDrive.Access?) {
        #if !PLAYERQA
        let env = ProcessInfo.processInfo.environment
        let configured = client(id: env["GOOGLE_OAUTH_CLIENT_ID"] ??
            Bundle.main.object(forInfoDictionaryKey: "FrameGoogleOAuthClientID") as? String,
            secret: env["GOOGLE_OAUTH_CLIENT_SECRET"] ??
            Bundle.main.object(forInfoDictionaryKey: "FrameGoogleOAuthClientSecret") as? String)
        let saved = decode(Client.self, at: credentials)
        let existing = decode(Access.self, at: session)
        if let saved, let existing { return (saved, existing) }
        let library = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        let locations = [library.appendingPathComponent("Containers/com.chaosplayer.mac/Data/Library"), library]
        for base in locations {
            let prefs = base.appendingPathComponent("Preferences/com.chaosplayer.mac.plist")
            guard let data = try? Data(contentsOf: prefs), let values = (try? PropertyListSerialization
                .propertyList(from: data, format: nil)) as? [String: Any],
                  let legacy = client(id: (values["chaosplayer.google.configured_client_id"] ??
                    values["chaosplayer.google.client_id"]) as? String,
                    secret: values["chaosplayer.google.configured_client_secret"] as? String) else { continue }
            let active = saved ?? configured ?? legacy
            try? write(active, at: credentials)
            if active == legacy, !UserDefaults.standard.bool(forKey: migrationKey),
               let old = decode(Access.self, at: base.appendingPathComponent(
                "Application Support/ChaosPlayer/Credentials/google_drive_tokens.dat")) {
                do { try save(old); return (active, old) }
                catch { return (active, nil) }
            }
            return (active, nil)
        }
        if let active = saved ?? configured { try? write(active, at: credentials); return (active, nil) }
        return (nil, nil)
        #else
        return (decode(Client.self,at:credentials),decode(Access.self,at:session))
        #endif
    }

    func save(_ access: FrameCloudDrive.Access) throws {
        try write(access, at: session)
        UserDefaults.standard.set(true, forKey: migrationKey)
    }

    func clearSession() throws {
        if fm.fileExists(atPath: session.path) { try fm.removeItem(at: session) }
        UserDefaults.standard.set(true, forKey: migrationKey)
    }

    func importClient(from url: URL) throws -> FrameCloudDrive.Client {
        struct DesktopClient: Decodable {
            struct Installed: Decodable { let client_id: String; let client_secret: String? }
            let installed: Installed
        }
        guard let imported = decode(DesktopClient.self, at: url)?.installed,
              let client = client(id: imported.client_id, secret: imported.client_secret),
              client.id.hasSuffix(".apps.googleusercontent.com") else {
            throw FrameCloudDrive.Failure.invalidConfiguration
        }
        try write(client, at: credentials)
        return client
    }

    private func client(id: String?, secret: String?) -> Client? {
        guard let id = id?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else { return nil }
        return Client(id: id, secret: secret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func write(_ value: some Encodable, at url: URL) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
