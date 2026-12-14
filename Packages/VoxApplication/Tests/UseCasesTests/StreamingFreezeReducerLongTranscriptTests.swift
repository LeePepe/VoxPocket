import XCTest
@testable import UseCases

final class StreamingFreezeReducerLongTranscriptTests: XCTestCase {
    func testCumulativeTranscriptPreservesAllFrozenSentencesAcrossWindows() {
        var reducer = StreamingFreezeReducer()
        let first = "第一句。" + String(repeating: "甲", count: 620)
        let second = first + "第二句。" + String(repeating: "乙", count: 620)
        let third = second + "第三句。尾巴"

        _ = reducer.reduce(snapshot: first, refined: first)
        _ = reducer.reduce(snapshot: second, refined: second)
        let output = reducer.reduce(snapshot: third, refined: third)

        XCTAssertTrue(output.contains("第一句。"))
        XCTAssertTrue(output.contains("第二句。"))
        XCTAssertTrue(output.contains("第三句。"))
        XCTAssertTrue(output.hasSuffix("尾巴"))
    }
}
