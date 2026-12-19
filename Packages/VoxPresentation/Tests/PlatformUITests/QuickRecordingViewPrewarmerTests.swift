#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import PlatformUI

@MainActor
final class QuickRecordingViewPrewarmerTests: XCTestCase {
    func testPreparingEmptyViewDoesNotPresentAWindowOrChangeFocus() async throws {
        let prewarmer = QuickRecordingViewPrewarmer()
        let visible = Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber))
        let key = NSApp.keyWindow
        XCTAssertFalse(prewarmer.isPrepared)
        try await prewarmer.prepare()
        XCTAssertTrue(prewarmer.isPrepared)
        try await prewarmer.prepare()
        XCTAssertEqual(Set(NSApp.windows.filter(\.isVisible).map(\.windowNumber)), visible)
        XCTAssertTrue(NSApp.keyWindow === key)
    }

    func testCancelledPreparationCanBeRetriedWithoutMarkingItPrepared() async throws {
        let prewarmer = QuickRecordingViewPrewarmer()
        let preparation = Task { @MainActor in try await prewarmer.prepare() }
        preparation.cancel()
        do {
            try await preparation.value
            XCTFail("已取消的预热不应继续")
        } catch is CancellationError {
            XCTAssertFalse(prewarmer.isPrepared)
        }
        try await prewarmer.prepare()
        XCTAssertTrue(prewarmer.isPrepared)
    }

    func testCancelBeforeFirstPressPreventsDeferredWork() async throws {
        let prewarmer = QuickRecordingViewPrewarmer()
        prewarmer.schedule()
        prewarmer.schedule()
        XCTAssertTrue(prewarmer.isScheduled)
        prewarmer.cancelPending()
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(prewarmer.isPrepared)
        XCTAssertFalse(prewarmer.isScheduled)
    }

    func testScheduledWarmupCompletesOnceAndCanBeRescheduledAfterCancellation() async throws {
        let prewarmer = QuickRecordingViewPrewarmer()
        prewarmer.schedule()
        prewarmer.cancelPending()
        prewarmer.schedule()
        // 等待实际完成状态，而不是假定低优先级任务在固定墙钟时刻已获得执行权。
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while (!prewarmer.isPrepared || prewarmer.isScheduled) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(prewarmer.isPrepared)
        XCTAssertFalse(prewarmer.isScheduled)
        prewarmer.schedule()
        XCTAssertFalse(prewarmer.isScheduled)
    }
}
#endif
