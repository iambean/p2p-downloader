import Darwin
import Foundation
import XCTest
@testable import P2PCore

final class DriveLocalStoreTests: XCTestCase {
    func testLocalPlaybackOnlyUsesResidentFilesInMixedMediaBatch() {
        let root = URL(fileURLWithPath: "/drive")
        func item(_ name: String, resident: Bool) -> DriveLocalStore.Item {
            .init(id: name, url: root.appendingPathComponent(name), isDirectory: false,
                  size: 1024, modified: .distantPast, isResident: resident)
        }
        let movie = item("local.mp4", resident: true)
        let photo = item("local.jpg", resident: true)
        let items = [movie, photo, item("remote.mp4", resident: false), item("remote.jpg", resident: false)]
        let found = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        XCTAssertEqual(DriveLocalStore.localPlaybackURLs(in: found), [movie.id: movie.url, photo.id: photo.url])
    }

    func testWaitingForFinderPermissionDoesNotBlockTheCacheOrCloudFallback() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = DispatchQueue(label: "fixture.blocked-file-provider")
        provider.suspend()
        defer { provider.resume() }
        let store = try XCTUnwrap(DriveLocalStore(account: "fixture@example.test", cloudStorage: root,
                                                 cacheRoot: root, finderQueue: provider))
        await store.saveFolder(Data([1]), id: "root")
        let stamp = await store.directoryStamp([])
        XCTAssertNil(stamp)
        let listing = await store.list([])
        XCTAssertNil(listing)
        let hit = await store.cachedFolder("root")
        XCTAssertEqual(hit?.data, Data([1]))
    }

    func testMatchingAccountAndItemIDsSurviveRenamesAndRejectSymlinks() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        func tag(_ url: URL, _ id: String) throws {
            let data = Data(id.utf8)
            let result = data.withUnsafeBytes { setxattr(url.path, "com.google.drivefs.item-id", $0.baseAddress, $0.count, 0, 0) }
            if result != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
        }
        for account in ["first", "second"] {
            let dir = root.appendingPathComponent("GoogleDrive-\(account)@example.test/My Drive")
            let nested = dir.appendingPathComponent("Renamed")
            try fm.createDirectory(at: nested, withIntermediateDirectories: true)
            try tag(dir, "root-id")
            try tag(nested, "folder")
            let file = nested.appendingPathComponent("film.mov")
            try Data(account.utf8).write(to: file)
            try tag(file, account + "-file")
        }
        let cache = root.appendingPathComponent("cache")
        let store = try XCTUnwrap(DriveLocalStore(account: "FIRST@example.test", cloudStorage: root, cacheRoot: cache))
        let trail = [(id: "folder", name: "Old name")]
        let listed = await store.list(trail)
        XCTAssertEqual(listed?.map(\.id), ["first-file"])
        let found = await store.locate([(id: "first-file", name: "old.mov")], in: trail)
        XCTAssertEqual(found["first-file"]?.url.lastPathComponent, "film.mov")
        let wrong = await store.locate([(id: "second-file", name: "film.mov")], in: trail)
        XCTAssertTrue(wrong.isEmpty)
        try fm.createSymbolicLink(at: found["first-file"]!.url.deletingLastPathComponent().appendingPathComponent("alias.mov"),
                                  withDestinationURL: root.appendingPathComponent("GoogleDrive-second@example.test/My Drive/Renamed/film.mov"))
        let alias = await store.locate([(id: "second-file", name: "alias.mov")], in: trail)
        XCTAssertTrue(alias.isEmpty)
        let payload = Data("folder snapshot".utf8)
        await store.saveFolder(payload, id: "folder")
        let reopened = try XCTUnwrap(DriveLocalStore(account: "first@example.test", cloudStorage: root, cacheRoot: cache))
        let hit = await reopened.cachedFolder("folder")
        XCTAssertEqual(hit?.data, payload)
        XCTAssertTrue(hit?.fresh == true)
        let other = try XCTUnwrap(DriveLocalStore(account: "second@example.test", cloudStorage: root, cacheRoot: cache))
        let miss = await other.cachedFolder("folder")
        XCTAssertNil(miss)
        let one = await store.blobURL(id: "id", revision: "1", suffix: "jpg")
        let two = await store.blobURL(id: "id", revision: "2", suffix: "jpg")
        XCTAssertNotEqual(one, two)
        await store.invalidate()
        await store.saveFolder(payload, id: "folder")
        let cleared = await reopened.cachedFolder("folder")
        XCTAssertNil(cleared)
    }
}
