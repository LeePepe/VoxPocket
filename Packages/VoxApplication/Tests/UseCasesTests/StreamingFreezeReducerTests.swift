import XCTest
@testable import UseCases

final class StreamingFreezeReducerTests: XCTestCase {
    func testSentenceFreezeUsesNewlineNotLetterN() {
        var reducer = StreamingFreezeReducer()
        XCTAssertEqual(reducer.reduce(snapshot: "first", refined: "first refined"), "first refined")
        XCTAssertEqual(reducer.reduce(snapshot: "first\nsecond", refined: "first refined\nsecond"), "first refined\nsecond")
        XCTAssertEqual(reducer.reduce(snapshot: "firstnsecond", refined: "first refined n second"), "first refined n second")
    }

    func testFreezeKeepsPrecedingContextAndAppendsOnlyNonOverlappingTail() {
        var reducer = StreamingFreezeReducer()
        let first = String(repeating: "a", count: 250) + "。"
        _ = reducer.reduce(snapshot: first, refined: first)
        let refined = first + " next sentence"
        let output = reducer.reduce(snapshot: first + "\n", refined: refined)
        XCTAssertTrue(output.hasPrefix(String(first.suffix(240))))
        XCTAssertEqual(output.components(separatedBy: " next sentence").count - 1, 1)
    }
}
