import Foundation
import XCTest
@testable import CoreModels

final class PipelineTimingRecordTests: XCTestCase {
    func testFormatDurationUsesMillisecondsUnderOneSecondAndTenthsAbove() {
        XCTAssertEqual(PipelineTimingRecord.formatDuration(ms: -10), "0ms")
        XCTAssertEqual(PipelineTimingRecord.formatDuration(ms: 0), "0ms")
        XCTAssertEqual(PipelineTimingRecord.formatDuration(ms: 320), "320ms")
        XCTAssertEqual(PipelineTimingRecord.formatDuration(ms: 999), "999ms")
        XCTAssertEqual(PipelineTimingRecord.formatDuration(ms: 1000), "1.0s")
        XCTAssertEqual(PipelineTimingRecord.formatDuration(ms: 1240), "1.2s")
        XCTAssertEqual(PipelineTimingRecord.formatDuration(ms: 2350), "2.4s")
    }

    func testSummaryDetailLinesAndTotalPostReleaseMs() {
        let complete = PipelineTimingRecord(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            entryPoint: .quickRecording,
            asrDurationMs: 320,
            refinementDurationMs: 540,
            asrProviderLabel: "豆包 Seed-ASR",
            llmProviderLabel: "Azure Foundry"
        )
        XCTAssertEqual(complete.totalPostReleaseMs, 860)
        XCTAssertEqual(complete.compactSummary, "识别 320ms · 精炼 540ms")
        XCTAssertEqual(complete.asrDetailLine, "最近识别：320ms（豆包 Seed-ASR）")
        XCTAssertEqual(complete.refinementDetailLine, "最近精炼：540ms（Azure Foundry）")
        XCTAssertEqual(
            complete.historyRowLabel(timeText: "14:20:05"),
            "14:20:05 [快捷] 识别 320ms · 精炼 540ms"
        )
    }

    func testSkippedRefinementNeverFabricatesZeroMilliseconds() {
        let skipped = PipelineTimingRecord(
            timestamp: Date(timeIntervalSince1970: 1_700_000_100),
            entryPoint: .workspace,
            asrDurationMs: 1200,
            refinementDurationMs: nil,
            asrProviderLabel: "Apple Speech",
            llmProviderLabel: "   "
        )
        XCTAssertNil(skipped.refinementDurationMs)
        XCTAssertNil(skipped.llmProviderLabel)
        XCTAssertEqual(skipped.totalPostReleaseMs, 1200)
        XCTAssertEqual(skipped.compactSummary, "识别 1.2s · 精炼 跳过")
        XCTAssertEqual(skipped.asrDetailLine, "最近识别：1.2s（Apple Speech）")
        XCTAssertEqual(skipped.refinementDetailLine, "最近精炼：跳过")
        XCTAssertEqual(
            skipped.historyRowLabel(timeText: "09:05:10"),
            "09:05:10 [主窗] 识别 1.2s · 精炼 跳过"
        )
    }

    func testMissingBothDurationsProducesNilTotalAndDashPlaceholder() {
        let missing = PipelineTimingRecord(
            entryPoint: .quickRecording,
            asrDurationMs: nil,
            refinementDurationMs: nil,
            asrProviderLabel: "",
            llmProviderLabel: nil
        )
        XCTAssertNil(missing.totalPostReleaseMs)
        XCTAssertNil(missing.asrProviderLabel)
        XCTAssertEqual(missing.compactSummary, "识别 — · 精炼 跳过")
        XCTAssertEqual(missing.asrDetailLine, "最近识别：—")
        XCTAssertEqual(missing.refinementDetailLine, "最近精炼：跳过")
    }
}
