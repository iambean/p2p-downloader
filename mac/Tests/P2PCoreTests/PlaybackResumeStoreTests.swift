import Foundation
import XCTest
import P2PCore

final class PlaybackResumeStoreTests: XCTestCase {
    func testPositionSurvivesRestoringTheStoreAndClearsAfterPlaybackCompletes() throws {
        let suite = "MoraPlaybackTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = PlaybackResumeStore.key(for: "drive:sample-one")
        let second = PlaybackResumeStore.key(for: "drive:sample-two")
        let store = PlaybackResumeStore(defaults: defaults)
        store.record(117.5, for: first)
        store.record(42, for: second)
        store.record(.infinity, for: first)
        let reopened = PlaybackResumeStore(defaults: defaults)
        XCTAssertEqual(reopened.position(for: first), 117.5)
        XCTAssertEqual(reopened.position(for: second), 42)
        reopened.record(120, for: first, completed: true)
        XCTAssertEqual(store.position(for: first), 0)
        XCTAssertEqual(store.position(for: second), 42)
    }

    func testFileIdentityDistinguishesReplacedContent() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data([1]).write(to: file)
        let original = PlaybackResumeStore.fileKey(file)
        XCTAssertEqual(PlaybackResumeStore.fileKey(file), original)
        try Data([1, 2, 3]).write(to: file, options: .atomic)
        XCTAssertNotEqual(PlaybackResumeStore.fileKey(file), original)
    }
}
