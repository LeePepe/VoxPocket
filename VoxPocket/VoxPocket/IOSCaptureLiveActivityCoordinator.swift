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

/// 串行且按 generation 校验的 iOS 灵动岛生命周期协调器（遵守宪法 IV 隐私红线：绝不向 ActivityKit 提交转写/精炼正文，仅发送计时、波形、阶段与字数指标）。
///
/// - 所有写操作按提交顺序串行排队执行；
/// - 每次 `start` 递增 `generation`，在挂起点前后重新校验当前仍属于该 `generation` 且处于 `isListeningGenerationActive`，
///   防止清理旧 Activity 期间收到取消/失败/完成事件后残留幽灵录音卡片；
/// - `ActivityUIDismissalPolicy.after` 仅控制锁屏保留时间，调用 `end` 会立即从灵动岛移除活动；
///   因此在完成剪贴板回执 / 错误提示时，先保持活动处于完成/错误态短暂展示（默认 5s / 4s，且按 generation 守护、可被新一轮 `start` 或 `abort` 立即取消），
///   窗口期满后再结束活动，同时为状态设置 `staleDate` 以在后台挂起导致定时任务暂停时至少标记为已过期。
@available(iOS 16.2, *)
@MainActor
final class IOSCaptureLiveActivityCoordinator {
    private let client: any CaptureLiveActivityClient
    private let clipboardReceiptDisplayDuration: Duration
    private let errorAlertDisplayDuration: Duration
    private let onRequestError: (@MainActor (_ destinationRaw: String) -> Void)?

    private var generation: UInt64 = 0
    private var isListeningGenerationActive = false
    private var activeStartedAt: Date?
    private var activeBars: [Double] = VoxCaptureIslandDisplayMapper.defaultRestBars
    private var activeCharacterCount: Int = 0
    private var tailTask: Task<Void, Never>?
    private var scheduledDismissTask: Task<Void, Never>?

    init(
        client: (any CaptureLiveActivityClient)? = nil,
        clipboardReceiptDisplayDuration: Duration = .seconds(5),
        errorAlertDisplayDuration: Duration = .seconds(4),
        onRequestError: (@MainActor (_ destinationRaw: String) -> Void)? = nil
    ) {
        self.client = client ?? SystemCaptureLiveActivityClient()
        self.clipboardReceiptDisplayDuration = clipboardReceiptDisplayDuration
        self.errorAlertDisplayDuration = errorAlertDisplayDuration
        self.onRequestError = onRequestError
    }

    /// 供测试同步等待已入队的全部生命周期操作完成（不含仍在倒计时的延迟收起任务）。
    func waitForIdle() async {
        await tailTask?.value
    }

    /// 供测试等待延迟收起任务也全部结束。
    func waitForScheduledDismiss() async {
        await scheduledDismissTask?.value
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

    private func cancelScheduledDismiss() {
        scheduledDismissTask?.cancel()
        scheduledDismissTask = nil
    }

    private func scheduleDynamicIslandDismiss(
        after delay: Duration,
        expectedGeneration: UInt64,
        finalContent: ActivityContent<VoxCaptureActivityAttributes.ContentState>
    ) {
        cancelScheduledDismiss()
        scheduledDismissTask = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, self.generation == expectedGeneration else { return }
            self.scheduledDismissTask = nil
            self.enqueue { [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                await self.client.endAll(content: finalContent, dismissalPolicy: .immediate)
            }
        }
    }

    func start(modeRaw: String, startedAt: Date) {
        cancelScheduledDismiss()
        generation &+= 1
        let expectedGeneration = generation
        isListeningGenerationActive = true
        activeStartedAt = startedAt
        activeBars = VoxCaptureIslandDisplayMapper.defaultRestBars
        activeCharacterCount = 0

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
                    characterCount: self.activeCharacterCount,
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
        characterCount: Int
    ) {
        let expectedGeneration = generation
        guard isListeningGenerationActive else { return }
        activeBars = VoxCaptureIslandDisplayMapper.normalizedBars(audioBars)
        activeCharacterCount = max(0, characterCount)
        let capturedBars = activeBars
        let capturedCount = activeCharacterCount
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
                    characterCount: capturedCount,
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
        characterCount: Int
    ) {
        let expectedGeneration = generation
        // 进入转写/润色阶段表示采集录音态已结束，但不递增代次以免丢弃后续属于同一次采集的阶段切换。
        isListeningGenerationActive = false
        activeCharacterCount = max(0, characterCount)
        let capturedBars = activeBars
        let capturedCount = activeCharacterCount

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
                    characterCount: capturedCount,
                    title: title,
                    subtitle: nil
                ),
                staleDate: nil
            )
            await self.client.updateAll(content: updated, alertConfiguration: nil)
        }
    }

    func completeWithReceipt(
        modeRaw: String,
        todoID: String?,
        priority: String,
        completedSubtasks: Int,
        totalSubtasks: Int,
        characterCount: Int
    ) {
        // 标记当前录音代次结束，阻止挂起中的 start 恢复后创建新的 listening Activity。
        isListeningGenerationActive = false
        let expectedGeneration = generation
        let capturedCount = max(0, characterCount)
        activeStartedAt = nil
        activeCharacterCount = 0

        enqueue { [weak self] in
            guard let self else { return }
            guard self.generation == expectedGeneration else { return }
            let destination = VoxCaptureIslandDestination.inferred(from: modeRaw)
            let hasInteractiveTodo = destination == .todo && (todoID != nil && !(todoID?.isEmpty ?? true))
            let receiptBanner = VoxCaptureIslandDisplayMapper.defaultReceiptBanner(
                for: destination,
                characterCount: capturedCount
            )
            // 遵守宪法 IV 隐私红线：无论是剪贴板还是待办回执，ActivityKit 均只使用固定非敏感状态标题，
            // 绝不透出由语音转写/提炼派生的待办标题或正文（实际待办标题仅留在 App 沙箱内）。
            let fixedStatusTitle = destination == .clipboard ? receiptBanner : "已存入待办"
            let finalState = VoxCaptureActivityAttributes.ContentState(
                mode: destination.legacyModeLabel,
                destination: destination,
                elapsedSeconds: 0,
                recordingStartedAt: nil,
                isRecording: false,
                phase: hasInteractiveTodo ? .todoFocusPinned : .completedReceipt,
                audioBars: VoxCaptureIslandDisplayMapper.defaultRestBars,
                characterCount: capturedCount,
                todoID: hasInteractiveTodo ? todoID : nil,
                title: fixedStatusTitle,
                subtitle: nil,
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
            // 让用户在后台快捷指令录音完成后明确感知结果（仅状态与字数指标，不含正文）。
            let alertConfig: AlertConfiguration = {
                if destination == .clipboard {
                    let bodyText = capturedCount > 0
                        ? "已复制 \(capturedCount) 字到系统剪贴板，可直接粘贴"
                        : "文字已写入系统剪贴板，可直接粘贴"
                    return AlertConfiguration(
                        title: "已复制到剪贴板",
                        body: LocalizedStringResource(stringLiteral: bodyText),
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
                // ActivityUIDismissalPolicy.after 仅控制锁屏保留时长，调用 end 会立即从灵动岛撤下活动；
                // 因此先保持活动处于完成态短暂展示（默认 5 秒）供用户确认灵动岛回执，到期后再结束活动。
                self.scheduleDynamicIslandDismiss(
                    after: self.clipboardReceiptDisplayDuration,
                    expectedGeneration: expectedGeneration,
                    finalContent: finalContent
                )
            }
        }
    }

    func fail(modeRaw: String, reason: String) {
        isListeningGenerationActive = false
        let expectedGeneration = generation
        activeStartedAt = nil
        activeCharacterCount = 0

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
                characterCount: 0,
                title: reason,
                subtitle: nil,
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
            self.scheduleDynamicIslandDismiss(
                after: self.errorAlertDisplayDuration,
                expectedGeneration: expectedGeneration,
                finalContent: errorContent
            )
        }
    }

    func abort() {
        cancelScheduledDismiss()
        generation &+= 1
        let expectedGeneration = generation
        isListeningGenerationActive = false
        activeStartedAt = nil
        activeCharacterCount = 0

        enqueue { [weak self] in
            guard let self else { return }
            guard self.generation == expectedGeneration else { return }
            await self.client.endAll(content: nil, dismissalPolicy: .immediate)
        }
    }
}
#endif
