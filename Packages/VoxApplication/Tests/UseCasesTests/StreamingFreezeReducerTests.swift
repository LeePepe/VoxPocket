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
        XCTAssertTrue(output.hasPrefix(first))
        XCTAssertEqual(output.components(separatedBy: " next sentence").count - 1, 1)
    }

    func testPauseFreezeUsesCharacterUnitsAndFinalizesTrailingPartialOnce() {
        var reducer = StreamingFreezeReducer()
        let family = "👩‍👩‍👧‍👦"
        let raw = String(repeating: family, count: 650)

        _ = reducer.reduce(snapshot: raw, refined: raw)
        XCTAssertLessThanOrEqual(reducer.pendingDelta.count, 600)
        let final = reducer.finalize(snapshot: raw, refined: raw)

        XCTAssertEqual(final, raw)
        XCTAssertEqual(reducer.finalize(snapshot: raw, refined: "revised"), raw)
    }

    func testOverlapDeduplicatesRevisedPunctuationAndKeepsTwoSentenceContext() {
        var reducer = StreamingFreezeReducer()
        _ = reducer.reduce(snapshot: "First. Second. Third.", refined: "First. Second. Third.")
        let output = reducer.reduce(
            snapshot: "First. Second. Third. fourth",
            refined: "First. Second. Third! Third! fourth"
        )

        XCTAssertEqual(output, "First. Second. Third! fourth")
        XCTAssertLessThanOrEqual(reducer.overlapContext.count, 240)
        XCTAssertTrue(reducer.overlapContext.contains("Second."))
        XCTAssertTrue(reducer.overlapContext.contains("Third"))
    }

    func testEmptyRefinementKeepsRawOrPreviouslyRenderedOutput() {
        var empty = StreamingFreezeReducer()
        XCTAssertEqual(empty.reduce(snapshot: "raw snapshot", refined: ""), "raw snapshot")

        var rendered = StreamingFreezeReducer()
        let first = rendered.reduce(snapshot: "raw sentence.", refined: "refined sentence.")
        XCTAssertEqual(rendered.reduce(snapshot: "raw sentence. new raw", refined: ""), first)
    }

    func testRepeatedSentenceSupportedByRawSnapshotIsPreserved() {
        var reducer = StreamingFreezeReducer()
        XCTAssertEqual(
            reducer.reduce(snapshot: "Yes. Yes.", refined: "Yes. Yes."),
            "Yes. Yes."
        )
    }

    func testSameLengthRawAndRefinedRevisionsReplaceFrozenPrefix() {
        var reducer = StreamingFreezeReducer()
        _ = reducer.reduce(snapshot: "hello!", refined: "hello!")
        let rawRevision = reducer.reduce(snapshot: "hullo!", refined: "hullo!")
        XCTAssertEqual(rawRevision, "hullo!")

        let refinedRevision = reducer.reduce(snapshot: "hullo!", refined: "hello!")
        XCTAssertEqual(refinedRevision, "hello!")
        XCTAssertFalse(refinedRevision.contains("hullo!hello!"))
    }

    func testRawFallbackRequiresBothFortyEightCharactersAndMoreThanThreeTimes() {
        var belowDifference = StreamingFreezeReducer()
        _ = belowDifference.reduce(snapshot: String(repeating: "r", count: 60), refined: String(repeating: "f", count: 13))
        XCTAssertFalse(belowDifference.shouldUseRawFallback)

        var exactRatio = StreamingFreezeReducer()
        _ = exactRatio.reduce(snapshot: String(repeating: "r", count: 192), refined: String(repeating: "f", count: 64))
        XCTAssertFalse(exactRatio.shouldUseRawFallback)

        var extreme = StreamingFreezeReducer()
        let raw = String(repeating: "r", count: 160)
        XCTAssertEqual(extreme.reduce(snapshot: raw, refined: String(repeating: "f", count: 50)), raw)
        XCTAssertTrue(extreme.shouldUseRawFallback)
    }
}
