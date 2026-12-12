import XCTest
@testable import UseCases

final class StreamingFreezeReducerContinuationTests: XCTestCase {
    func testCumulativeContinuationDoesNotDuplicateFrozenSentence() {
        var reducer = StreamingFreezeReducer()
        _ = reducer.reduce(snapshot: "Hello.", refined: "Hello.")
        let output = reducer.reduce(snapshot: "Hello. world", refined: "Hello. world")
        XCTAssertEqual(output, "Hello. world")
        XCTAssertFalse(output.contains("Hello.Hello"))
    }
}
