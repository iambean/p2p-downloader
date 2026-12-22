import XCTest
@testable import P2PCore

final class PythonRuntimeTests: XCTestCase {
    func testFindsVersionedPythonBeforeUnavailableSystemStub() {
        let candidates = PythonRuntime.candidates(override: nil, roots: ["/brew", "/local"]) { root in
            root == "/brew" ? ["python3.12", "python3.13", "python3.9", "python3.14-config"] : ["python3.11"]
        }
        XCTAssertEqual(candidates, ["/brew/python3", "/local/python3", "/brew/python3.13",
                                    "/brew/python3.12", "/local/python3.11", "/usr/bin/python3"])
        var attempted: [String] = []
        let result = PythonRuntime.resolve(candidates: candidates) { path in
            attempted.append(path)
            return path == "/brew/python3.13"
        }
        XCTAssertEqual(result, "/brew/python3.13")
        XCTAssertEqual(attempted, Array(candidates.prefix(3)))
    }

    func testSkipsBrokenOverridesAndDuplicateCandidates() {
        let candidates = PythonRuntime.candidates(override: "/brew/python3", roots: ["/brew"]) { _ in [] }
        var attempted: [String] = []
        XCTAssertNil(PythonRuntime.resolve(candidates: ["relative"] + candidates) { path in
            attempted.append(path)
            return false
        })
        XCTAssertEqual(attempted, ["/brew/python3", "/usr/bin/python3"])
    }
}
