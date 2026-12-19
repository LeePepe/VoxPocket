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
        let coordinator = IOSCaptureLiveActivityCoordinator(client: client)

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
        let coordinator = IOSCaptureLiveActivityCoordinator(client: client)

        coordinator.start(modeRaw: "text", startedAt: Date(timeIntervalSince1970: 1_000))
        await client.waitUntilCleanupEntered()

        // 清理挂起期间采集已经完成并回执剪贴板，绝不能在恢复后又 request 一个新的 listening Activity
        coordinator.completeWithReceipt(
            modeRaw: "text",
            todoID: nil,
            title: "已复制到剪贴板",
            priority: "P1",
            completedSubtasks: 0,
            totalSubtasks: 0,
            previewText: "快速语音文本"
        )
        client.resumeCleanup()
        await coordinator.waitForIdle()

        #expect(client.requestedStates.isEmpty)
        #expect(client.updatedStates.last?.phase == .completedReceipt)
        #expect(client.updatedStates.last?.destination == .clipboard)
        #expect(client.updatedStates.last?.statusReceiptText == "已复制到剪贴板")
        #expect(client.endedPhases.last == .completedReceipt)
    }

    @available(iOS 16.2, *)
    @MainActor
    @Test func serializesNormalClipboardLifecycleAndErrorAlert() async throws {
        let client = FakeCaptureLiveActivityClient()
        let coordinator = IOSCaptureLiveActivityCoordinator(client: client)

        let startedAt = Date(timeIntervalSince1970: 2_000)
        coordinator.start(modeRaw: "text", startedAt: startedAt)
        coordinator.updateStream(
            modeRaw: "text",
            elapsedSeconds: 2,
            startedAt: startedAt,
            audioBars: [0.3, 0.6, 0.9, 0.6, 0.3],
            previewText: "测试实时字幕"
        )
        await coordinator.waitForIdle()

        coordinator.transitionPhase(
            phaseRaw: "refining",
            modeRaw: "text",
            title: "AI 润色中…",
            subtitle: nil,
            previewText: "测试实时字幕"
        )
        coordinator.completeWithReceipt(
            modeRaw: "text",
            todoID: nil,
            title: "已复制到剪贴板",
            priority: "P1",
            completedSubtasks: 0,
            totalSubtasks: 0,
            previewText: "测试实时字幕。"
        )
        await coordinator.waitForIdle()

        let firstRequested = try #require(client.requestedStates.first)
        #expect(client.requestedStates.count == 1)
        #expect(firstRequested.phase == .listening)
        #expect(firstRequested.destination == .clipboard)
        #expect(client.events == [
            "cleanup-begin",
            "cleanup-end",
            "request:listening",
            "update:listening:alert=false",
            "update:refining:alert=false",
            "update:completedReceipt:alert=true",
            "end:completedReceipt"
        ])

        // 验证空语音/失败路径进入 .errorAlert 并弹出提醒
        coordinator.start(modeRaw: "text", startedAt: Date(timeIntervalSince1970: 3_000))
        await coordinator.waitForIdle()
        coordinator.fail(modeRaw: "text", reason: "未检测到语音")
        await coordinator.waitForIdle()
        #expect(client.requestedStates.count == 2)
        #expect(client.updatedStates.last?.phase == .errorAlert)
        #expect(client.updatedStates.last?.title == "未检测到语音")
        #expect(client.endedPhases.last == .errorAlert)
    }
}
#endif
