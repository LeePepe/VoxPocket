import XCTest
@testable import UseCases

final class StreamingFreezeReducerRevisionTests: XCTestCase {
    func testSameLengthSuffixRevisionStillDetectsSentenceBoundary() {
        var reducer = StreamingFreezeReducer()
        _ = reducer.reduce(snapshot: "hello ", refined: "hello ")
        let output = reducer.reduce(snapshot: "hello.", refined: "hello.")
        XCTAssertEqual(output, "hello.")
    }
}
