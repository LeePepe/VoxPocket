#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import CoreModels
import Foundation
import WidgetUI

/// 可注入的 Live Activity 生命周期客户端抽象，便于对异步清理/取消/完成竞态做确定性单测。
@available(iOS 16.2, *)
@MainActor
protocol CaptureLiveActivityClient: Sendable {
    var areActivitiesEnabled: Bool { get }
    func endAllExistingImmediately() async
    func requestActivity(
        attributes: VoxCaptureActivityAttributes,
        content: ActivityContent<VoxCaptureActivityAttributes.ContentState>
    ) throws
    func updateAll(
        content: ActivityContent<VoxCaptureActivityAttributes.ContentState>,
        alertConfiguration: AlertConfiguration?
    ) async
    func endAll(
        content: ActivityContent<VoxCaptureActivityAttributes.ContentState>?,
        dismissalPolicy: ActivityUIDismissalPolicy
    ) async
}

@available(iOS 16.2, *)
@MainActor
struct SystemCaptureLiveActivityClient: CaptureLiveActivityClient {
    var areActivitiesEnabled: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    func endAllExistingImmediately() async {
        for existing in Activity<VoxCaptureActivityAttributes>.activities {
            await existing.end(nil, dismissalPolicy: .immediate)
        }
    }

    func requestActivity(
        attributes: VoxCaptureActivityAttributes,
        content: ActivityContent<VoxCaptureActivityAttributes.ContentState>
    ) throws {
        _ = try Activity.request(attributes: attributes, content: content, pushType: nil)
    }

    func updateAll(
        content: ActivityContent<VoxCaptureActivityAttributes.ContentState>,
        alertConfiguration: AlertConfiguration?
    ) async {
        for activity in Activity<VoxCaptureActivityAttributes>.activities {
            if let alertConfiguration {
                await activity.update(content, alertConfiguration: alertConfiguration)
            } else {
                await activity.update(content)
            }
        }
    }

    func endAll(
        content: ActivityContent<VoxCaptureActivityAttributes.ContentState>?,
        dismissalPolicy: ActivityUIDismissalPolicy
    ) async {
        for activity in Activity<VoxCaptureActivityAttributes>.activities {
            await activity.end(content, dismissalPolicy: dismissalPolicy)
        }
    }
}

/// 串行且按 generation 校验的 iOS 灵动岛生命周期协调器。
///
/// 解决 `start` 在 `await endAllExistingImmediately()` 挂起期间被取消/完成/失败/再次启动打断而残留幽灵录音卡片的竞态：
/// - 所有写操作按提交顺序串行排队执行；
/// - 每次 `start` 递增 `generation`，在挂起点前后重新校验当前仍属于该 `generation` 且处于 `isListeningGenerationActive`；
/// - 若在清理旧 Activity 期间收到取消/失败/完成事件，先置 `isListeningGenerationActive = false` 并推进代次，`start` 恢复后直接放弃 `Activity.request`。
@available(iOS 16.2, *)
@MainActor
final class IOSCaptureLiveActivityCoordinator {
    private let client: any CaptureLiveActivityClient
    private let onRequestError: (@MainActor (_ destinationRaw: String) -> Void)?

    private var generation: UInt64 = 0
    private var isListeningGenerationActive = false
    private var activeStartedAt: Date?
    private var activeBars: [Double] = VoxCaptureIslandDisplayMapper.defaultRestBars
    private var activePreviewText: String?
    private var tailTask: Task<Void, Never>?

    init(
        client: (any CaptureLiveActivityClient)? = nil,
        onRequestError: (@MainActor (_ destinationRaw: String) -> Void)? = nil
    ) {
        self.client = client ?? SystemCaptureLiveActivityClient()
        self.onRequestError = onRequestError
    }

    /// 供测试同步等待已入队的全部生命周期操作完成。
    func waitForIdle() async {
        await tailTask?.value
    }

    @discardableResult
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tailTask
        let next = Task { @MainActor in
            await previous?.value
            await operation()
        }
        tailTask = next
        return next
    }

    func start(modeRaw: String, startedAt: Date) {
        generation &+= 1
        let expectedGeneration = generation
        isListeningGenerationActive = true
        activeStartedAt = startedAt
        activeBars = VoxCaptureIslandDisplayMapper.defaultRestBars
        activePreviewText = nil

        enqueue { [weak self] in
            guard let self else { return }
            guard self.client.areActivitiesEnabled else { return }
            guard self.generation == expectedGeneration, self.isListeningGenerationActive else { return }

            // 启动新录音前先清理残留的旧 Live Activity，防止多张旧卡片重叠。
            await self.client.endAllExistingImmediately()

            // 挂起点恢复后必须重新校验代次与录音态：若清理期间已被取消、失败、完成或新一轮启动，绝不创建幽灵录音卡片。
            guard self.generation == expectedGeneration, self.isListeningGenerationActive else { return }

            let destination = VoxCaptureIslandDestination.inferred(from: modeRaw)
            let attributes = VoxCaptureActivityAttributes(sessionID: UUID().uuidString)
            let content = ActivityContent(
                state: VoxCaptureActivityAttributes.ContentState(
                    mode: destination.legacyModeLabel,
                    destination: destination,
                    elapsedSeconds: 0,
                    recordingStartedAt: startedAt,
                    isRecording: true,
                    phase: .listening,
                    audioBars: self.activeBars,
                    livePreviewText: self.activePreviewText,
                    title: "正在聆听…"
                ),
                staleDate: nil
            )
            // iOS 音频边界：开始录音态不触发带提示音的 AlertConfiguration，
            // 避免系统提示音录进麦克风或打断正在激活的 AVAudioSession；
            // 开始态依靠高辨识度 Compact 红点波形 + 原生计时器及展开态波形卡片呈现。
            do {
                try self.client.requestActivity(attributes: attributes, content: content)
            } catch {
                self.onRequestError?(destination.rawValue)
            }
        }
    }

    func updateStream(
        modeRaw: String,
        elapsedSeconds: Int,
        startedAt: Date?,
        audioBars: [Double],
        previewText: String?
    ) {
        let expectedGeneration = generation
        guard isListeningGenerationActive else { return }
        activeBars = VoxCaptureIslandDisplayMapper.normalizedBars(audioBars)
        if let previewText {
            activePreviewText = previewText
        }
        let capturedBars = activeBars
        let capturedPreview = activePreviewText
        let resolvedStart = startedAt ?? activeStartedAt

        enqueue { [weak self] in
            guard let self else { return }
            guard self.generation == expectedGeneration, self.isListeningGenerationActive else { return }
            let destination = VoxCaptureIslandDestination.inferred(from: modeRaw)
            let updated = ActivityContent(
                state: VoxCaptureActivityAttributes.ContentState(
                    mode: destination.legacyModeLabel,
                    destination: destination,
                    elapsedSeconds: elapsedSeconds,
                    recordingStartedAt: resolvedStart,
                    isRecording: true,
                    phase: .listening,
                    audioBars: capturedBars,
                    livePreviewText: capturedPreview,
                    title: "正在聆听…"
                ),
                staleDate: nil
            )
            await self.client.updateAll(content: updated, alertConfiguration: nil)
        }
    }

    func transitionPhase(
        phaseRaw: String,
        modeRaw: String,
        title: String,
        subtitle: String?,
        previewText: String?
    ) {
        let expectedGeneration = generation
        // 进入转写/润色阶段表示采集录音态已结束，但不递增值以免丢弃后续属于同一次采集的阶段切换。
        isListeningGenerationActive = false
        if let previewText {
            activePreviewText = previewText
        }
        let capturedBars = activeBars
        let capturedPreview = previewText ?? activePreviewText

        enqueue { [weak self] in
            guard let self else { return }
            guard self.generation == expectedGeneration else { return }
            let destination = VoxCaptureIslandDestination.inferred(from: modeRaw)
            let phase = VoxCaptureIslandPhase(rawValue: phaseRaw) ?? .transcribing
            let updated = ActivityContent(
                state: VoxCaptureActivityAttributes.ContentState(
                    mode: destination.legacyModeLabel,
                    destination: destination,
                    elapsedSeconds: 0,
                    recordingStartedAt: nil,
                    isRecording: false,
                    phase: phase,
                    audioBars: capturedBars,
                    livePreviewText: capturedPreview,
                    title: title,
                    subtitle: subtitle
                ),
                staleDate: nil
            )
            await self.client.updateAll(content: updated, alertConfiguration: nil)
        }
    }

    func completeWithReceipt(
        modeRaw: String,
        todoID: String?,
        title: String,
        priority: String,
        completedSubtasks: Int,
        totalSubtasks: Int,
        previewText: String?
    ) {
        // 标记当前录音代次结束，阻止挂起中的 start 恢复后创建新的 listening Activity。
        isListeningGenerationActive = false
        let expectedGeneration = generation
        let capturedPreview = previewText ?? activePreviewText
        activeStartedAt = nil
        activePreviewText = nil

        enqueue { [weak self] in
            guard let self else { return }
            guard self.generation == expectedGeneration else { return }
            let destination = VoxCaptureIslandDestination.inferred(from: modeRaw)
            let hasInteractiveTodo = destination == .todo && (todoID != nil && !(todoID?.isEmpty ?? true))
            let receiptBanner = VoxCaptureIslandDisplayMapper.defaultReceiptBanner(for: destination)
            let resolvedTitle = destination == .clipboard ? receiptBanner : title
            let finalState = VoxCaptureActivityAttributes.ContentState(
                mode: destination.legacyModeLabel,
                destination: destination,
                elapsedSeconds: 0,
                recordingStartedAt: nil,
                isRecording: false,
                phase: hasInteractiveTodo ? .todoFocusPinned : .completedReceipt,
                audioBars: VoxCaptureIslandDisplayMapper.defaultRestBars,
                livePreviewText: capturedPreview,
                todoID: hasInteractiveTodo ? todoID : nil,
                title: resolvedTitle,
                priorityBadge: priority,
                completedSubtasks: hasInteractiveTodo ? completedSubtasks : 0,
                totalSubtasks: hasInteractiveTodo ? totalSubtasks : 0,
                statusReceiptText: receiptBanner
            )
            let finalContent = ActivityContent(
                state: finalState,
                staleDate: Date().addingTimeInterval(hasInteractiveTodo ? 8 * 3600 : 10)
            )
            // 录音已结束且 AVAudioSession 已释放：可通过 AlertConfiguration 触发系统展开提示，
            // 让用户在后台快捷指令录音完成后明确感知结果。
            let alertConfig: AlertConfiguration = {
                if destination == .clipboard {
                    return AlertConfiguration(
                        title: "已复制到剪贴板",
                        body: "润色文字已写入剪贴板，可直接粘贴",
                        sound: .default
                    )
                } else {
                    return AlertConfiguration(
                        title: "已存入待办",
                        body: "新语音待办已整理入库",
                        sound: .default
                    )
                }
            }()
            await self.client.updateAll(content: finalContent, alertConfiguration: alertConfig)
            if !hasInteractiveTodo {
                // 使用系统级 dismissalPolicy(.after) 替代依赖后台易挂起的 Task.sleep，
                // 确保剪贴板回执展示足够时间（6 秒）后自动优雅收起。
                await self.client.endAll(
                    content: finalContent,
                    dismissalPolicy: .after(Date().addingTimeInterval(6))
                )
            }
        }
    }

    func fail(modeRaw: String, reason: String) {
        isListeningGenerationActive = false
        let expectedGeneration = generation
        activeStartedAt = nil
        activePreviewText = nil

        enqueue { [weak self] in
            guard let self else { return }
            guard self.generation == expectedGeneration else { return }
            let destination = VoxCaptureIslandDestination.inferred(from: modeRaw)
            let errorState = VoxCaptureActivityAttributes.ContentState(
                mode: destination.legacyModeLabel,
                destination: destination,
                elapsedSeconds: 0,
                recordingStartedAt: nil,
                isRecording: false,
                phase: .errorAlert,
                audioBars: VoxCaptureIslandDisplayMapper.defaultRestBars,
                livePreviewText: reason,
                title: reason,
                statusReceiptText: "请重试"
            )
            let errorContent = ActivityContent(
                state: errorState,
                staleDate: Date().addingTimeInterval(6)
            )
            let alertConfig = AlertConfiguration(
                title: "录音未完成",
                body: LocalizedStringResource(stringLiteral: reason),
                sound: .default
            )
            await self.client.updateAll(content: errorContent, alertConfiguration: alertConfig)
            await self.client.endAll(
                content: errorContent,
                dismissalPolicy: .after(Date().addingTimeInterval(4))
            )
        }
    }

    func abort() {
        generation &+= 1
        let expectedGeneration = generation
        isListeningGenerationActive = false
        activeStartedAt = nil
        activePreviewText = nil

        enqueue { [weak self] in
            guard let self else { return }
            guard self.generation == expectedGeneration else { return }
            await self.client.endAll(content: nil, dismissalPolicy: .immediate)
        }
    }
}
#endif
