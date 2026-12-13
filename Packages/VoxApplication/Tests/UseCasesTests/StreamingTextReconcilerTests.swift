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
}
