import Foundation
import XCTest
@testable import P2PCore

/// These tests exercise only the native-to-bridge request policy. The helper
/// process records whether a request received `_youtubeCookies`, but never
/// receives real account data.
final class AnonymousPreviewTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var value = 0

        func increment() {
            lock.lock()
            value += 1
            lock.unlock()
        }
    }

    private func makeBridgeScript(at url: URL) throws {
        let source = #"""
        import json
        import sys
        from pathlib import Path

        state = Path(sys.argv[sys.argv.index('--state-dir') + 1])
        log = state / 'bridge-log.jsonl'
        state.mkdir(parents=True, exist_ok=True)
        request = json.load(sys.stdin)
        log.parent.mkdir(parents=True, exist_ok=True)
        with log.open('a', encoding='utf-8') as stream:
            stream.write(json.dumps({
                'action': request.get('action'),
                'cookies': '_youtubeCookies' in request,
            }) + '\n')

        source = request.get('source', '')
        if 'challenge' in source and request.get('action') == 'preview':
            print(json.dumps({
                'error': 'YouTube requires verification',
                'diagnostic': {
                    'code': 'youtube_bot_verification',
                    'stage': 'preview',
                    'upstream': 'ERROR: Sign in to confirm you are not a bot',
                },
            }))
        elif 'generic-403' in source:
            print(json.dumps({
                'error': 'YouTube rejected the request',
                'diagnostic': {
                    'code': 'youtube_http_403',
                    'stage': 'preview',
                    'upstream': 'ERROR: HTTP Error 403: Forbidden',
                },
            }))
        else:
            print(json.dumps({'preview': {
                'kind': 'video',
                'title': 'Fixture video',
                'channel': None,
                'source': source,
                'playlistSource': None,
                'entries': [{'id': 'jNQXAC9IVRw', 'title': 'Fixture video', 'channel': None, 'duration': 1}],
                'skipped': 0,
                'destination': '/tmp/fixture-download',
            }}))
        """#
        try source.write(to: url, atomically: true, encoding: .utf8)
    }

    private func makeCookieProvider(_ counter: Counter) -> @MainActor () async -> [YouTubeSessionCookie] {
        let cookie = YouTubeSessionCookie(cookie: HTTPCookie(properties: [
            .domain: ".youtube.com",
            .path: "/",
            .name: "SID",
            .value: "fixture-only",
        ])!)!
        return { @MainActor in
            counter.increment()
            return [cookie]
        }
    }

    private func stateWithSavedSession(_ root: URL) throws -> URL {
        let state = root.appendingPathComponent("state")
        let marker = state.appendingPathComponent("runtime/youtube-session/webkit-enabled")
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("enabled".utf8).write(to: marker)
        return state
    }

    func testPublicPreviewWithSavedSessionStaysAnonymous() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("bridge.py")
        try makeBridgeScript(at: script)
        let state = try stateWithSavedSession(root)
        let counter = Counter()
        let client = BridgeClient(script: script, stateDirectory: state.path,
                                  youtubeCookies: makeCookieProvider(counter))
        _ = try await client.request(["action": "preview", "source": "https://www.youtube.com/watch?v=public", "output": "/tmp/fixture-download"])
        XCTAssertEqual(counter.value, 0)
        let log = try String(contentsOf: state.appendingPathComponent("bridge-log.jsonl"), encoding: .utf8)
        XCTAssertEqual(log.split(separator: "\n").count, 1)
        XCTAssertTrue(log.contains("\"action\": \"preview\""))
        XCTAssertTrue(log.contains("\"cookies\": false"))
    }

    func testExplicitVerificationChallengeRetriesOnceWithSavedSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("bridge.py")
        try makeBridgeScript(at: script)
        let state = try stateWithSavedSession(root)
        let counter = Counter()
        let client = BridgeClient(script: script, stateDirectory: state.path,
                                  youtubeCookies: makeCookieProvider(counter))
        let reply = try await client.request(["action": "preview", "source": "https://www.youtube.com/watch?v=challenge", "output": "/tmp/fixture-download"])
        XCTAssertEqual(reply.preview?.title, "Fixture video")
        XCTAssertEqual(counter.value, 1)
        let log = try String(contentsOf: state.appendingPathComponent("bridge-log.jsonl"), encoding: .utf8)
        XCTAssertEqual(log.split(separator: "\n").count, 2)
        XCTAssertTrue(log.contains("\"action\": \"preview\", \"cookies\": false"))
        XCTAssertTrue(log.contains("\"action\": \"previewWithSession\", \"cookies\": true"))
    }

    func testGenericForbiddenResponseNeverReadsSavedSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("bridge.py")
        try makeBridgeScript(at: script)
        let state = try stateWithSavedSession(root)
        let counter = Counter()
        let client = BridgeClient(script: script, stateDirectory: state.path,
                                  youtubeCookies: makeCookieProvider(counter))
        do {
            _ = try await client.request(["action": "preview", "source": "https://www.youtube.com/watch?v=generic-403", "output": "/tmp/fixture-download"])
            XCTFail("generic 403 should remain an anonymous failure")
        } catch let failure as BridgeFailure {
            XCTAssertEqual(failure.diagnosticInfo?.code, "youtube_http_403")
        }
        XCTAssertEqual(counter.value, 0)
        let log = try String(contentsOf: state.appendingPathComponent("bridge-log.jsonl"), encoding: .utf8)
        XCTAssertEqual(log.split(separator: "\n").count, 1)
        XCTAssertTrue(log.contains("\"cookies\": false"))
    }

    func testChallengeWithoutSavedSessionDoesNotRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let script = root.appendingPathComponent("bridge.py")
        try makeBridgeScript(at: script)
        let state = root.appendingPathComponent("state")
        let counter = Counter()
        let client = BridgeClient(script: script, stateDirectory: state.path,
                                  youtubeCookies: makeCookieProvider(counter))
        do {
            _ = try await client.request(["action": "preview", "source": "https://www.youtube.com/watch?v=challenge", "output": "/tmp/fixture-download"])
            XCTFail("challenge should remain an anonymous failure without a saved session")
        } catch let failure as BridgeFailure {
            XCTAssertEqual(failure.diagnosticInfo?.code, "youtube_bot_verification")
        }
        XCTAssertEqual(counter.value, 0)
        let log = try String(contentsOf: state.appendingPathComponent("bridge-log.jsonl"), encoding: .utf8)
        XCTAssertEqual(log.split(separator: "\n").count, 1)
    }
}
