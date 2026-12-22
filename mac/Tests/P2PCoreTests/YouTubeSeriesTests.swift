import XCTest
@testable import P2PCore

final class YouTubeSeriesTests: XCTestCase {
    private func preview() throws -> YouTubePreview {
        let raw = #"{"kind":"playlist","title":"Example","source":"playlist","entries":[{"id":"a","title":"第12集","playlist_index":13},{"id":"b","title":"预告"},{"id":"c","title":"第 7 集和第 8 集"}],"skipped":1,"destination":"/tmp"}"#
        return try JSONDecoder().decode(YouTubePreview.self, from: Data(raw.utf8))
    }

    func testUserChoosesEditionAndOriginalPositionSurvives() throws {
        let input = try preview()
        var draft = YouTubeSeriesDraft()
        XCTAssertNil(draft.confirmed(input).seriesUUID)
        draft.enabled = true
        draft.title = "大明王朝 1566"
        draft.total = "42"
        XCTAssertTrue(draft.isValid(input))
        let result = draft.confirmed(input)
        XCTAssertEqual(result.entries[0].episodeNumber, 12)
        XCTAssertEqual(result.entries[0].playlist_index, 13)
        XCTAssertNil(result.entries[1].episodeNumber)
        XCTAssertNil(result.entries[2].episodeNumber)
        XCTAssertEqual(result.seriesUUID, draft.newID)
        draft.numbers["a"] = "47"
        XCTAssertFalse(draft.isValid(input))
        draft.numbers["a"] = ""
        XCTAssertNil(draft.confirmed(input).entries[0].episodeNumber)
    }
}
