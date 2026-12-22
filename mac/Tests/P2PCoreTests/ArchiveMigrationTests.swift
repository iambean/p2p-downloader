import XCTest
@testable import P2PCore

final class ArchiveMigrationTests: XCTestCase {
    func testCompletedResultIsNotRetried() throws {
        let data = Data(#"{"status":"completed","retry":false,"message":"2 disks"}"#.utf8)
        let result = ArchiveMigrationOutput.parse(data, exitStatus: 0)
        XCTAssertEqual(result.status, "completed")
        XCTAssertFalse(result.retry)
        XCTAssertEqual(result.message, "2 disks")
    }

    func testNeedsReviewIsVisibleWithoutAutomaticRetry() throws {
        let data = Data(#"{"status":"needs_review","retry":false,"pending":3}"#.utf8)
        let result = ArchiveMigrationOutput.parse(data, exitStatus: 0)
        XCTAssertEqual(result.status, "needs_review")
        XCTAssertEqual(result.pending, 3)
        XCTAssertFalse(result.retry)
    }

    func testProgressLinesCanPrecedeFinalResult() throws {
        let data = Data("scanning disk\n{\"status\":\"retry\",\"retry\":true}\n".utf8)
        let result = ArchiveMigrationOutput.parse(data, exitStatus: 1)
        XCTAssertEqual(result.status, "retry")
        XCTAssertTrue(result.retry)
    }

    func testMissingResultIsRetryable() throws {
        let result = ArchiveMigrationOutput.parse(Data("temporary failure\n".utf8),
                                                   stderr: Data("Python unavailable".utf8), exitStatus: 1)
        XCTAssertEqual(result.status, "retry")
        XCTAssertTrue(result.retry)
        XCTAssertEqual(result.message, "Python unavailable")
    }

    func testFullCheckWinsOverSpecificMountNotifications() {
        var targets = ArchiveMigrationTargets()
        targets.enqueue(volumeUUID: "disk-a")
        targets.enqueue(volumeUUID: "disk-b")
        targets.enqueue(volumeUUID: nil)
        let first = targets.take()
        XCTAssertTrue(first.all)
        XCTAssertTrue(first.volumeUUIDs.isEmpty)
        targets.enqueue(volumeUUID: "disk-c")
        XCTAssertEqual(targets.take().volumeUUIDs, ["disk-c"])
    }

    func testNonZeroExitCannotBecomeSuccessful() {
        let data = Data(#"{"status":"completed","retry":false}"#.utf8)
        let result = ArchiveMigrationOutput.parse(data, stderr: Data("failed".utf8), exitStatus: 1)
        XCTAssertEqual(result.status, "retry")
        XCTAssertTrue(result.retry)
    }
}
