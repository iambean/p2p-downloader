import CryptoKit
import Foundation
import XCTest
import P2PCore

final class FrameDriveCompletionPageTests: XCTestCase {
    func testResponseHasAByteLengthAndASingleAllowedAddressCleanupScript() throws {
        let response = FrameDriveCompletionPage.response(for: .connected, localization: L10n(.chinese))
        let separator = try XCTUnwrap(response.range(of: Data("\r\n\r\n".utf8)))
        let header = String(decoding: response[..<separator.lowerBound], as: UTF8.self)
        let body = String(decoding: response[separator.upperBound...], as: UTF8.self)
        XCTAssertTrue(header.contains("Content-Length: \(body.utf8.count)"))
        XCTAssertTrue(header.contains("Cache-Control: no-store"))
        XCTAssertTrue(header.contains("Referrer-Policy: no-referrer"))
        XCTAssertTrue(header.contains("Content-Type: text/html; charset=utf-8"))
        let script = "history.replaceState(null, '', '/oauth2complete');"
        let hash = Data(SHA256.hash(data: Data(script.utf8))).base64EncodedString()
        XCTAssertTrue(header.contains("script-src 'sha256-\(hash)'"))
        XCTAssertTrue(body.contains("<script>\(script)</script>"))
        XCTAssertTrue(body.contains("<h1>Google Drive 已连接</h1>"))
    }

    func testCancellationAndFailureOfferTheSameReturnActionInEnglish() throws {
        let cases: [(FrameDriveCompletionPage.Outcome, String)] = [
            (.cancelled, "Google Drive authorization cancelled"),
            (.failed, "Could not connect Google Drive")
        ]
        for (outcome, heading) in cases {
            let html = String(decoding: FrameDriveCompletionPage.response(for: outcome, localization: L10n(.english)), as: UTF8.self)
            XCTAssertTrue(html.contains("<h1>\(heading)</h1>"))
            XCTAssertTrue(html.contains("<a href=\"\(FrameDriveCompletionPage.returnURL)\">Return to Mora</a>"))
            XCTAssertFalse(html.contains("<h1>Google Drive connected</h1>"))
        }
        XCTAssertTrue(FrameDriveCompletionPage.isReturnURL(try XCTUnwrap(URL(string: FrameDriveCompletionPage.returnURL))))
        XCTAssertFalse(FrameDriveCompletionPage.isReturnURL(try XCTUnwrap(URL(string: FrameDriveCompletionPage.returnURL + "?code=test"))))
    }
}
