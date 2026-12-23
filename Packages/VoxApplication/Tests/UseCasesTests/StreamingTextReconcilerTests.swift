import XCTest
@testable import UseCases

final class StreamingTextReconcilerTests: XCTestCase {
    func testSharedReconcilerMatchesCompatibilityFacadeAcrossRepresentativeStream() {
        var shared = StreamingTextReconciler()
        var compatibility = StreamingFreezeReducer()
        let inputs = [
            ("First.", "First."),
            ("First. Second.", "First. Second."),
            ("First. Second. Third.", "First. Second. Third."),
            ("First. Second. Third. fourth", "First. Second. Third! Third! fourth"),
        ]

        for (snapshot, refined) in inputs {
            XCTAssertEqual(
                shared.reduce(snapshot: snapshot, refined: refined),
                compatibility.reduce(snapshot: snapshot, refined: refined)
            )
            XCTAssertEqual(shared.frozenOutput, compatibility.frozenOutput)
            XCTAssertEqual(shared.overlapContext, compatibility.overlapContext)
            XCTAssertEqual(shared.pendingDelta, compatibility.pendingDelta)
            XCTAssertEqual(shared.shouldUseRawFallback, compatibility.shouldUseRawFallback)
        }

        XCTAssertEqual(
            shared.finalize(snapshot: inputs.last!.0, refined: inputs.last!.1),
            compatibility.finalize(snapshot: inputs.last!.0, refined: inputs.last!.1)
        )
        XCTAssertEqual(
            shared.finalize(snapshot: "changed", refined: "changed"),
            compatibility.finalize(snapshot: "changed", refined: "changed")
        )
    }

    func testSharedReconcilerHandlesRawFallbackAndIdempotentFinalize() {
        var reconciler = StreamingTextReconciler()
        let raw = String(repeating: "r", count: 160)
        let refined = String(repeating: "f", count: 50)

        XCTAssertEqual(reconciler.reduce(snapshot: raw, refined: refined), raw)
        XCTAssertTrue(reconciler.shouldUseRawFallback)
        XCTAssertEqual(reconciler.finalize(snapshot: raw, refined: refined), raw)
        XCTAssertEqual(reconciler.finalize(snapshot: "different", refined: "different"), raw)
    }

    func testShortSentenceCollapsingToPurePunctuationFallsBackToRaw() {
        let cases: [(raw: String, collapsed: String)] = [
            ("今天天气真好", "。"),
            ("今天天气真好。", "。"),
            ("Hello world", "."),
            ("测试一下123", "！？…   \n"),
        ]

        for (raw, collapsed) in cases {
            var reconciler = StreamingTextReconciler()
            XCTAssertTrue(
                StreamingTextReconciler.isExtremeDivergence(raw: raw, refined: collapsed),
                "Expected pure-punctuation collapse to trigger fallback for raw=\(raw)"
            )
            XCTAssertEqual(reconciler.reduce(snapshot: raw, refined: collapsed), raw)
            XCTAssertTrue(reconciler.shouldUseRawFallback)
            XCTAssertEqual(reconciler.finalize(snapshot: raw, refined: collapsed), raw)

            var windows = StreamingRefinementWindows()
            windows.begin(raw, at: .now)
            let window = windows.next(in: raw)
            XCTAssertNotNil(window)
            if let window {
                windows.complete(window, refined: collapsed)
            }
            XCTAssertTrue(windows.diverged)
            XCTAssertEqual(windows.result(for: raw), raw)
        }
    }

    func testNormalShortSentenceRefinementIsPreserved() {
        var reconciler = StreamingTextReconciler()
        let raw = "今天天气真好"
        let refined = "今天天气真好。"

        XCTAssertFalse(StreamingTextReconciler.isExtremeDivergence(raw: raw, refined: refined))
        XCTAssertEqual(reconciler.reduce(snapshot: raw, refined: refined), refined)
        XCTAssertFalse(reconciler.shouldUseRawFallback)
        XCTAssertEqual(reconciler.finalize(snapshot: raw, refined: refined), refined)

        // 当原文与精炼结果均仅含标点时，不误判为崩溃
        XCTAssertFalse(StreamingTextReconciler.isExtremeDivergence(raw: "...", refined: "。"))

        var windows = StreamingRefinementWindows()
        windows.begin(raw, at: .now)
        let window = windows.next(in: raw)
        XCTAssertNotNil(window)
        if let window {
            windows.complete(window, refined: refined)
        }
        XCTAssertFalse(windows.diverged)
        XCTAssertEqual(windows.result(for: raw), refined)
    }

    func testMultiSentenceSnapshotWithinMaximumDeltaUsesSingleWindow() {
        var windows = StreamingRefinementWindows()
        let snapshot = "第一句。第二句"
        windows.begin(snapshot, at: .now)

        let firstWindow = windows.next(in: snapshot)
        XCTAssertEqual(firstWindow?.raw, snapshot)
        XCTAssertEqual(firstWindow?.freezes, false)
        if let firstWindow {
            windows.complete(firstWindow, refined: "第一句。第二句。")
        }
        XCTAssertEqual(windows.result(for: snapshot), "第一句。第二句。")
    }

    func testMultiSentenceSnapshotEndingWithTerminatorFreezesInSingleWindow() {
        var windows = StreamingRefinementWindows()
        let snapshot = "第一句。第二句！"
        windows.begin(snapshot, at: .now)

        let firstWindow = windows.next(in: snapshot)
        XCTAssertEqual(firstWindow?.raw, snapshot)
        XCTAssertEqual(firstWindow?.freezes, true)
        if let firstWindow {
            windows.complete(firstWindow, refined: "第一句。第二句！")
        }
        XCTAssertNil(windows.next(in: snapshot))
        XCTAssertEqual(windows.result(for: snapshot), "第一句。第二句！")
    }

    func testOversizedSnapshotSplitsAcrossFrozenWindows() {
        var windows = StreamingRefinementWindows()
        let firstSentence = String(repeating: "甲", count: 400) + "。"
        let trailing = String(repeating: "乙", count: 260)
        let snapshot = firstSentence + trailing
        windows.begin(snapshot, at: .now)

        let firstWindow = windows.next(in: snapshot)
        XCTAssertEqual(firstWindow?.raw, firstSentence)
        XCTAssertEqual(firstWindow?.freezes, true)
        if let firstWindow {
            windows.complete(firstWindow, refined: firstSentence)
        }

        let secondWindow = windows.next(in: snapshot)
        XCTAssertEqual(secondWindow?.raw, trailing)
        XCTAssertEqual(secondWindow?.freezes, false)
        if let secondWindow {
            windows.complete(secondWindow, refined: trailing + "。")
        }
        XCTAssertEqual(windows.result(for: snapshot), firstSentence + trailing + "。")
    }
}
