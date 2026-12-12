import Foundation
import XCTest
@testable import PlatformAdapters

final class FocusedContextSnapshotReaderTests: XCTestCase {
    func testSecureAndPasswordClassificationsRejectBeforeReadingText() {
        XCTAssertEqual(FocusedContextSnapshotReader.classify(role: nil, subrole: "AXPasswordField"), .unreadable)
        XCTAssertEqual(FocusedContextSnapshotReader.classify(role: "AXTextField", subrole: nil), .unreadable)
        XCTAssertEqual(
            FocusedContextSnapshotReader.classify(role: "AXTextField", subrole: "AXSecureTextField"),
            .secure
        )
        XCTAssertEqual(
            FocusedContextSnapshotReader.classify(role: "AXTextField", subrole: "AXPasswordField"),
            .secure
        )

        for classification in [
            FocusedContextSnapshotReader.Classification.secure,
            .unreadable
        ] {
            var operationsCalled: [String] = []
            let result = FocusedContextSnapshotReader.read(
                application: application,
                operations: FocusedContextSnapshotReader.Operations(
                    classify: { operationsCalled.append("classify"); return classification },
                    hasStringValue: { operationsCalled.append("value"); return true },
                    selectedRange: { operationsCalled.append("range"); return CFRange(location: 0, length: 0) },
                    stringForRange: { _ in operationsCalled.append("text"); return "synthetic" },
                    elementIdentifier: { nil }
                )
            )

            XCTAssertNil(result)
            XCTAssertEqual(operationsCalled, ["classify"])
        }
    }

    func testUnrecognizedElementReadsValueOnlyAfterSafeClassification() {
        var operationsCalled: [String] = []
        let result = FocusedContextSnapshotReader.read(
            application: application,
            operations: FocusedContextSnapshotReader.Operations(
                classify: { operationsCalled.append("classify"); return .other },
                hasStringValue: { operationsCalled.append("value"); return false },
                selectedRange: { operationsCalled.append("range"); return nil },
                stringForRange: { _ in operationsCalled.append("text"); return nil },
                elementIdentifier: { nil }
            )
        )

        XCTAssertNil(result)
        XCTAssertEqual(operationsCalled, ["classify", "value"])
    }

    func testParameterizedRangesAndReturnedStringsRespectCharacterCaps() throws {
        var requestedRanges: [(Int, Int)] = []
        var checkedValue = false
        let oversizedValue = String(repeating: "x", count: 1_201)
        let result = FocusedContextSnapshotReader.read(
            application: application,
            operations: FocusedContextSnapshotReader.Operations(
                classify: { .textInput },
                hasStringValue: { checkedValue = true; return true },
                selectedRange: { CFRange(location: 300, length: 1_200) },
                stringForRange: { range in
                    requestedRanges.append((range.location, range.length))
                    return oversizedValue
                },
                elementIdentifier: { "field" }
            )
        )

        let snapshot = try XCTUnwrap(result)
        XCTAssertFalse(checkedValue)
        XCTAssertEqual(requestedRanges.count, 3)
        XCTAssertEqual(requestedRanges[0].0, 300)
        XCTAssertEqual(requestedRanges[0].1, 1_200)
        XCTAssertEqual(requestedRanges[1].0, 100)
        XCTAssertEqual(requestedRanges[1].1, 200)
        XCTAssertEqual(requestedRanges[2].0, 1_500)
        XCTAssertEqual(requestedRanges[2].1, 100)
        XCTAssertEqual(snapshot.selected.count, 1_200)
        XCTAssertEqual(snapshot.prefix.count, 200)
        XCTAssertEqual(snapshot.suffix.count, 100)
    }

    func testFailedRangeAndParameterizedReadsReturnNil() {
        let failedRange = FocusedContextSnapshotReader.read(
            application: application,
            operations: FocusedContextSnapshotReader.Operations(
                classify: { .textInput },
                hasStringValue: { false },
                selectedRange: { nil },
                stringForRange: { _ in "synthetic" },
                elementIdentifier: { nil }
            )
        )
        XCTAssertNil(failedRange)

        for failedRead in 1...3 {
            var readIndex = 0
            let result = FocusedContextSnapshotReader.read(
                application: application,
                operations: FocusedContextSnapshotReader.Operations(
                    classify: { .textInput },
                    hasStringValue: { false },
                    selectedRange: { CFRange(location: 300, length: 1) },
                    stringForRange: { _ in
                        readIndex += 1
                        return readIndex == failedRead ? nil : "synthetic"
                    },
                    elementIdentifier: { nil }
                )
            )

            XCTAssertNil(result)
        }
    }

    func testOversizedOrOverflowingSelectedRangesAreRejectedBeforeTextReads() {
        for range in [
            CFRange(location: 0, length: 1_201),
            CFRange(location: Int.max, length: 1),
            CFRange(location: -1, length: 0)
        ] {
            var textRead = false
            let result = FocusedContextSnapshotReader.read(
                application: application,
                operations: FocusedContextSnapshotReader.Operations(
                    classify: { .textInput },
                    hasStringValue: { false },
                    selectedRange: { range },
                    stringForRange: { _ in textRead = true; return "synthetic" },
                    elementIdentifier: { nil }
                )
            )

            XCTAssertNil(result)
            XCTAssertFalse(textRead)
        }
    }

    private var application: FocusedApplicationIdentity {
        FocusedApplicationIdentity(bundleID: "example.editor", appName: "Editor")
    }
}
