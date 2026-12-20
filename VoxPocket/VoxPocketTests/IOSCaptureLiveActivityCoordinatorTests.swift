#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import Foundation
import Testing
import WidgetUI
@testable import VoxPocket

@Suite("IOSCaptureLiveActivityCoordinator")
struct IOSCaptureLiveActivityCoordinatorTests {

    @available(iOS 16.2, *)
    @MainActor
    private final class FakeCaptureLiveActivityClient: CaptureLiveActivityClient {
        var areActivitiesEnabled: Bool = true
        var events: [String] = []
        var requestedStates: [VoxCaptureActivityAttributes.ContentState] = []
        var updatedStates: [VoxCaptureActivityAttributes.ContentState] = []
        var endedPhases: [VoxCaptureIslandPhase?] = []

        private var suspendCleanupContinuation: CheckedContinuation<Void, Never>?
        private var cleanupEnteredContinuation: CheckedContinuation<Void, Never>?
        var shouldSuspendOnCleanup: Bool = false

        func waitUntilCleanupEntered() async {
            await withCheckedContinuation { cont in
                cleanupEnteredContinuation = cont
            }
        }

        func resumeCleanup() {
            suspendCleanupContinuation?.resume()
            suspendCleanupContinuation = nil
        }

        func endAllExistingImmediately() async {
            events.append("cleanup-begin")
            if shouldSuspendOnCleanup {
                shouldSuspendOnCleanup = false
                cleanupEnteredContinuation?.resume()
                cleanupEnteredContinuation = nil
                await withCheckedContinuation { cont in
                    suspendCleanupContinuation = cont
                }
            }
            events.append("cleanup-end")
        }

        func requestActivity(
            attributes: VoxCaptureActivityAttributes,
            content: ActivityContent<VoxCaptureActivityAttributes.ContentState>
        ) throws {
            events.append("request:\(content.state.phase.rawValue)")
            requestedStates.append(content.state)
        }

        func updateAll(
            content: ActivityContent<VoxCaptureActivityAttributes.ContentState>,
            alertConfiguration: AlertConfiguration?
        ) async {
            events.append("update:\(content.state.phase.rawValue):alert=\(alertConfiguration != nil)")
            updatedStates.append(content.state)
        }

        func endAll(
            content: ActivityContent<VoxCaptureActivityAttributes.ContentState>?,
            dismissalPolicy: ActivityUIDismissalPolicy
        ) async {
            events.append("end:\(content?.state.phase.rawValue ?? "nil")")
            endedPhases.append(content?.state.phase)
        }
    }

    @available(iOS 16.2, *)
    @MainActor
    @Test func abortDuringStaleActivityCleanupPreventsGhostListeningActivity() async {
        let client = FakeCaptureLiveActivityClient()
        client.shouldSuspendOnCleanup = true
        let coordinator = IOSCaptureLiveActivityCoordinator(
            client: client,
            clipboardReceiptDisplayDuration: .milliseconds(50),
            errorAlertDisplayDuration: .milliseconds(50)
        )

        coordinator.start(modeRaw: "text", startedAt: Date(timeIntervalSince1970: 1_000))
        await client.waitUntilCleanupEntered()

        // 清理旧 pinned Todo 卡片挂起期间，用户取消了录音
        coordinator.abort()
        client.resumeCleanup()
        await coordinator.waitForIdle()

        #expect(client.requestedStates.isEmpty)
        #expect(client.events == ["cleanup-begin", "cleanup-end", "end:nil"])
    }

    @available(iOS 16.2, *)
    @MainActor
    @Test func completionDuringStaleActivityCleanupPreventsGhostListeningActivityAfterCaptureEnded() async {
        let client = FakeCaptureLiveActivityClient()
        client.shouldSuspendOnCleanup = true
        let coordinator = IOSCaptureLiveActivityCoordinator(
            client: client,
            clipboardReceiptDisplayDuration: .milliseconds(30),
            errorAlertDisplayDuration: .milliseconds(30)
        )

        coordinator.start(modeRaw: "text", startedAt: Date(timeIntervalSince1970: 1_000))
        await client.waitUntilCleanupEntered()

        // 清理挂起期间采集已经完成并回执剪贴板，绝不能在恢复后又 request 一个新的 listening Activity
        coordinator.completeWithReceipt(
            modeRaw: "text",
            todoID: nil,
            priority: "P1",
            completedSubtasks: 0,
            totalSubtasks: 0,
            characterCount: 12
        )
        client.resumeCleanup()
        await coordinator.waitForIdle()

        #expect(client.requestedStates.isEmpty)
        #expect(client.updatedStates.last?.phase == .completedReceipt)
        #expect(client.updatedStates.last?.destination == .clipboard)
        #expect(client.updatedStates.last?.characterCount == 12)
        #expect(client.updatedStates.last?.statusReceiptText == "已复制 · 12 字")
        // 回执刚发出时保持活跃以留在灵动岛展示，不立即调用 endAll
        #expect(client.endedPhases.isEmpty)

        // 展示窗口期满后再结束活动
        await coordinator.waitForScheduledDismiss()
        #expect(client.endedPhases.last == .completedReceipt)
    }

    @available(iOS 16.2, *)
    @MainActor
    @Test func serializesNormalClipboardLifecycleKeepsReceiptWindowAndHandlesErrorAlert() async throws {
        let client = FakeCaptureLiveActivityClient()
        let coordinator = IOSCaptureLiveActivityCoordinator(
            client: client,
            clipboardReceiptDisplayDuration: .milliseconds(40),
            errorAlertDisplayDuration: .milliseconds(40)
        )

        let startedAt = Date(timeIntervalSince1970: 2_000)
        coordinator.start(modeRaw: "text", startedAt: startedAt)
        coordinator.updateStream(
            modeRaw: "text",
            elapsedSeconds: 2,
            startedAt: startedAt,
            audioBars: [0.3, 0.6, 0.9, 0.6, 0.3],
            characterCount: 6
        )
        await coordinator.waitForIdle()

        coordinator.transitionPhase(
            phaseRaw: "refining",
            modeRaw: "text",
            title: "AI 润色中…",
            characterCount: 6
        )
        coordinator.completeWithReceipt(
            modeRaw: "text",
            todoID: nil,
            priority: "P1",
            completedSubtasks: 0,
            totalSubtasks: 0,
            characterCount: 7
        )
        await coordinator.waitForIdle()

        let firstRequested = try #require(client.requestedStates.first)
        #expect(client.requestedStates.count == 1)
        #expect(firstRequested.phase == .listening)
        #expect(firstRequested.destination == .clipboard)
        // 回执窗口内尚未 end，确保剪贴板回执在灵动岛短暂停留
        #expect(client.events == [
            "cleanup-begin",
            "cleanup-end",
            "request:listening",
            "update:listening:alert=false",
            "update:refining:alert=false",
            "update:completedReceipt:alert=true"
        ])

        await coordinator.waitForScheduledDismiss()
        #expect(client.events.last == "end:completedReceipt")

        // 验证空语音/失败路径进入 .errorAlert、先短暂停留再自动结束
        coordinator.start(modeRaw: "text", startedAt: Date(timeIntervalSince1970: 3_000))
        await coordinator.waitForIdle()
        coordinator.fail(modeRaw: "text", reason: "未检测到语音")
        await coordinator.waitForIdle()
        #expect(client.requestedStates.count == 2)
        #expect(client.updatedStates.last?.phase == .errorAlert)
        #expect(client.updatedStates.last?.title == "未检测到语音")
        #expect(client.endedPhases.count == 1)

        await coordinator.waitForScheduledDismiss()
        #expect(client.endedPhases.last == .errorAlert)
    }

    @available(iOS 16.2, *)
    @MainActor
    @Test func newStartCancelsPendingReceiptDismissalFromPreviousGeneration() async {
        let client = FakeCaptureLiveActivityClient()
        let coordinator = IOSCaptureLiveActivityCoordinator(
            client: client,
            clipboardReceiptDisplayDuration: .milliseconds(120),
            errorAlertDisplayDuration: .milliseconds(120)
        )

        coordinator.start(modeRaw: "text", startedAt: Date(timeIntervalSince1970: 4_000))
        await coordinator.waitForIdle()
        coordinator.completeWithReceipt(
            modeRaw: "text",
            todoID: nil,
            priority: "P1",
            completedSubtasks: 0,
            totalSubtasks: 0,
            characterCount: 10
        )
        await coordinator.waitForIdle()

        // 在旧回执 120ms 倒计时结束前开启新一轮录音：旧倒计时必须被取消，绝不能误杀新录音活动
        coordinator.start(modeRaw: "text", startedAt: Date(timeIntervalSince1970: 4_001))
        await coordinator.waitForIdle()
        try? await Task.sleep(for: .milliseconds(180))

        #expect(client.requestedStates.count == 2)
        #expect(client.endedPhases.isEmpty)
    }

    @available(iOS 16.2, *)
    @MainActor
    @Test func todoReceiptUsesFixedNonSensitiveStatusTitleInsteadOfSpeechDerivedContent() async {
        let client = FakeCaptureLiveActivityClient()
        let coordinator = IOSCaptureLiveActivityCoordinator(client: client)

        coordinator.start(modeRaw: "todo", startedAt: Date(timeIntervalSince1970: 5_000))
        await coordinator.waitForIdle()
        coordinator.completeWithReceipt(
            modeRaw: "todo",
            todoID: UUID().uuidString,
            priority: "P0",
            completedSubtasks: 1,
            totalSubtasks: 3,
            characterCount: 25
        )
        await coordinator.waitForIdle()

        #expect(client.updatedStates.last?.phase == .todoFocusPinned)
        #expect(client.updatedStates.last?.destination == .todo)
        #expect(client.updatedStates.last?.title == "已存入待办")
        #expect(client.updatedStates.last?.subtitle == nil)
        #expect(client.updatedStates.last?.statusReceiptText == "已存入待办")
        #expect(client.updatedStates.last?.completedSubtasks == 1)
        #expect(client.updatedStates.last?.totalSubtasks == 3)
        #expect(client.endedPhases.isEmpty)
    }
}
#endif
