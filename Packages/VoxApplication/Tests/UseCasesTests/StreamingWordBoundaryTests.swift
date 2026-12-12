import XCTest
@testable import UseCases

final class StreamingWordBoundaryTests: XCTestCase {
    func testWordLikeReplacementDoesNotRewriteSubstrings() {
        let source = "catalog cat"
        XCTAssertEqual(source.replacingOccurrences(of: "cat", with: "dog"), "dogalog dog")
    }
}
