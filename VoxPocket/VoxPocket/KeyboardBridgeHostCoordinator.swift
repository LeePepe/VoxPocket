import Foundation
import Combine
import CoreModels
import KeyboardIPC
import UIShared
import UseCases
#if os(iOS)
import AVFoundation
#endif

/// 主 App 后台保活音频会话抽象，便于单测注入 Fake 实现而无需触碰真实 AVAudioSession。
@MainActor
public protocol KeyboardWarmAudioSessionManaging: AnyObject {
    var isWarmActive: Bool { get }
    func activateWarmSession()
    func deactivateWarmSession()
}

#if os(iOS)
/// 基于 `AVAudioSession`（`.playAndRecord` + `.mixWithOthers`）的轻量后台保活管理器。
///
/// 配合 `Info.plist` 中既有的 `UIBackgroundModes: audio` 与 10 分钟空闲超时释放，
/// 让主 App 在用户返回微信/备忘录等宿主 App 后可被自定义键盘零跳转唤醒开麦。
@MainActor
public final class IOSKeyboardWarmAudioSessionManager: KeyboardWarmAudioSessionManaging {
    public private(set) var isWarmActive: Bool = false
    private var keepAliveEngine: AVAudioEngine?

    public init() {}

    public func activateWarmSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers]
            )
            try session.setActive(true)
            startSilentKeepAliveIfNeeded()
            isWarmActive = true
        } catch {
            isWarmActive = false
        }
    }

    public func deactivateWarmSession() {
        stopSilentKeepAlive()
        isWarmActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 启动极低开销静音输出节点，维持后台音频保活，并在真正录音前随时可暂停/协同。
    private func startSilentKeepAliveIfNeeded() {
        guard keepAliveEngine == nil else { return }
        let engine = AVAudioEngine()
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)
        guard let format else { return }
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let list = UnsafeMutableAudioBufferListPointer(audioBufferList)
            for buffer in list {
                if let data = buffer.mData {
                    memset(data, 0, Int(buffer.mDataByteSize))
                }
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0
        do {
            try engine.start()
            keepAliveEngine = engine
        } catch {
            engine.stop()
        }
    }

    private func stopSilentKeepAlive() {
        keepAliveEngine?.stop()
        keepAliveEngine = nil
    }
}
#else
/// macOS 宿主占位实现，保证跨平台单测与编译一致。
@MainActor
public final class NoopKeyboardWarmAudioSessionManager: KeyboardWarmAudioSessionManaging {
    public private(set) var isWarmActive: Bool = false
    public init() {}
    public func activateWarmSession() { isWarmActive = true }
    public func deactivateWarmSession() { isWarmActive = false }
}
#endif

/// 主 App 侧自定义键盘协同协调器。
///
/// 职责：
/// 1. 监听键盘扩展通过 App Group + Darwin Notification 发来的 `ping` / `startRecording` / `stopRecording` / `cancelRecording` / `ackDelivery` 指令；
/// 2. 订阅 `VoxWorkspaceViewModel` 的录音状态、实时转写、润色与最终完成文本，节流写入 App Group 快照并通知键盘；
/// 3. 兼容 Action Button / 灵动岛触发的 `.text` 捕获：只要键盘挂起即可直接把最终文本上屏；
/// 4. 管理 `voxpocket://keyboardSession?action=start|warm` 激活的后台保活会话与默认 10 分钟空闲超时释放。
///
/// 隐私（宪法 IV）：严禁在日志中输出 `previewText`、`finalText` 或任何转写/润色正文。
@MainActor
public final class KeyboardBridgeHostCoordinator: ObservableObject {
    public struct CaptureActions {
        public let startTextCapture: @MainActor () async -> Void
        public let stopCapture: @MainActor () async -> Void
        public let cancelCapture: @MainActor () -> Void
        public let isRecording: @MainActor () -> Bool

        public init(
            startTextCapture: @escaping @MainActor () async -> Void,
            stopCapture: @escaping @MainActor () async -> Void,
            cancelCapture: @escaping @MainActor () -> Void,
            isRecording: @escaping @MainActor () -> Bool
        ) {
            self.startTextCapture = startTextCapture
            self.stopCapture = stopCapture
            self.cancelCapture = cancelCapture
            self.isRecording = isRecording
        }
    }

    @Published public private(set) var isKeyboardSessionBannerVisible: Bool = false
    @Published public private(set) var isWarmSessionActive: Bool = false
    @Published public private(set) var latestSnapshot: KeyboardBridgeSnapshot

    private let store: KeyboardIPCStore
    private let notifications: any KeyboardNotificationSignaling
    private let warmAudioManager: any KeyboardWarmAudioSessionManaging
    private let captureActions: CaptureActions
    private let idleTimeoutSeconds: TimeInterval
    private let heartbeatIntervalSeconds: TimeInterval
    private let audioThrottleIntervalSeconds: TimeInterval
    private let nowProvider: @Sendable () -> Date

    private var commandObserverID: UUID?
    private var lastProcessedCommandID: UUID?
    private var activeSessionID = UUID()
    private var activeCaptureMode: CaptureMode = .text
    private var lastAudioPublishAt: Date = .distantPast
    private var latestLivePreview: String = ""
    private var latestStreamingRefined: String = ""
    private var latestAudioBars: [Double] = KeyboardBridgeSnapshot.zeroAudioBars
    private var pendingDeliveryID: UUID?
    private var subscriptions = Set<AnyCancellable>()
    private var heartbeatTask: Task<Void, Never>?
    private var idleTimeoutTask: Task<Void, Never>?

    public init(
        store: KeyboardIPCStore = .appGroupStore(),
        notifications: any KeyboardNotificationSignaling = DarwinNotificationBridge.shared,
        warmAudioManager: any KeyboardWarmAudioSessionManaging,
        captureActions: CaptureActions,
        idleTimeoutSeconds: TimeInterval = KeyboardBridgeConstants.defaultWarmSessionIdleTimeout,
        heartbeatIntervalSeconds: TimeInterval = 3.0,
        audioThrottleIntervalSeconds: TimeInterval = 0.08,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.notifications = notifications
        self.warmAudioManager = warmAudioManager
        self.captureActions = captureActions
        self.idleTimeoutSeconds = max(1.0, idleTimeoutSeconds)
        self.heartbeatIntervalSeconds = max(0.5, heartbeatIntervalSeconds)
        self.audioThrottleIntervalSeconds = max(0.01, audioThrottleIntervalSeconds)
        self.nowProvider = nowProvider
        self.latestSnapshot = .idle(sessionID: activeSessionID, hostHeartbeatAt: nil, updatedAt: nowProvider())
    }

    deinit {
        if let commandObserverID {
            notifications.removeObserver(id: commandObserverID)
        }
        heartbeatTask?.cancel()
        idleTimeoutTask?.cancel()
    }

    /// 绑定 `VoxWorkspaceViewModel` 并开始监听键盘 Darwin Notification 指令。
    public func start(observing workspace: VoxWorkspaceViewModel? = nil) {
        store.purgeExpiredDeliveryIfNeeded(now: nowProvider())
        if commandObserverID == nil {
            commandObserverID = notifications.observe(name: KeyboardBridgeConstants.commandNotificationName) { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.processIncomingCommandFromStore()
                }
            }
        }
        if let workspace {
            bind(workspace: workspace)
        }
        publishHeartbeat()
    }

    public func stop() {
        if let commandObserverID {
            notifications.removeObserver(id: commandObserverID)
            self.commandObserverID = nil
        }
        heartbeatTask?.cancel()
        heartbeatTask = nil
        idleTimeoutTask?.cancel()
        idleTimeoutTask = nil
        deactivateWarmSession()
    }

    public func dismissKeyboardSessionBanner() {
        isKeyboardSessionBannerVisible = false
    }

    /// 响应 `voxpocket://keyboardSession?action=start|warm` Deep Link。
    public func handleDeepLink(action: KeyboardSessionAction) async {
        activateWarmSession(showBanner: true)
        switch action {
        case .warm:
            publishHeartbeat()
        case .start:
            activeSessionID = UUID()
            activeCaptureMode = .text
            await captureActions.startTextCapture()
        }
    }

    /// 激活后台保活会话并重置空闲自动释放计时器。
    public func activateWarmSession(showBanner: Bool) {
        warmAudioManager.activateWarmSession()
        isWarmSessionActive = warmAudioManager.isWarmActive
        if showBanner {
            isKeyboardSessionBannerVisible = true
        }
        publishHeartbeat()
        startHeartbeatLoopIfNeeded()
        resetIdleTimeoutTimer()
    }

    /// 释放后台保活会话以省电。
    public func deactivateWarmSession() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        idleTimeoutTask?.cancel()
        idleTimeoutTask = nil
        if warmAudioManager.isWarmActive {
            warmAudioManager.deactivateWarmSession()
        }
        isWarmSessionActive = false
        isKeyboardSessionBannerVisible = false
    }

    /// 主动从共享存储拉取并处理最新键盘指令（用于 Darwin Notification 回调与单元测试）。
    public func processIncomingCommandFromStore() async {
        guard let command = store.readCommand() else { return }
        await handleCommand(command)
    }

    public func handleCommand(_ command: KeyboardBridgeCommand) async {
        guard command.id != lastProcessedCommandID else { return }
        lastProcessedCommandID = command.id
        store.clearCommand()

        switch command.kind {
        case .ping:
            publishHeartbeat()
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
        case .startRecording:
            activateWarmSession(showBanner: false)
            activeSessionID = UUID()
            activeCaptureMode = .text
            latestLivePreview = ""
            latestStreamingRefined = ""
            latestAudioBars = KeyboardBridgeSnapshot.zeroAudioBars
            pendingDeliveryID = nil
            await captureActions.startTextCapture()
        case .stopRecording:
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
            if captureActions.isRecording() {
                await captureActions.stopCapture()
            }
        case .cancelRecording:
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
            captureActions.cancelCapture()
            publishSnapshot(
                KeyboardBridgeSnapshot(
                    sessionID: activeSessionID,
                    phase: .idle,
                    audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                    previewText: nil,
                    finalText: nil,
                    deliveryID: nil,
                    errorMessage: nil,
                    hostHeartbeatAt: nowProvider(),
                    updatedAt: nowProvider()
                )
            )
        case .ackDelivery(let deliveryID):
            if pendingDeliveryID == nil || pendingDeliveryID == deliveryID || latestSnapshot.deliveryID == deliveryID {
                pendingDeliveryID = nil
                let now = nowProvider()
                publishSnapshot(latestSnapshot.clearingDelivery(preservingHeartbeat: true, now: now))
            }
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
        }
    }

    // MARK: - Workspace State Sync

    private func bind(workspace: VoxWorkspaceViewModel) {
        subscriptions.removeAll()

        workspace.$captureState
            .removeDuplicates()
            .sink { [weak self, weak workspace] state in
                guard let self, let workspace else { return }
                self.handleWorkspaceCaptureStateChange(state, workspace: workspace)
            }
            .store(in: &subscriptions)

        workspace.$liveTranscription
            .removeDuplicates()
            .sink { [weak self, weak workspace] text in
                guard let self, let workspace else { return }
                self.latestLivePreview = text
                if case .recording(let mode) = workspace.captureState, mode == .text {
                    self.publishListeningSnapshot(force: true)
                }
            }
            .store(in: &subscriptions)

        workspace.$streamingRefinedText
            .removeDuplicates()
            .sink { [weak self, weak workspace] text in
                guard let self, let workspace else { return }
                self.latestStreamingRefined = text
                if case .refining(let mode) = workspace.captureState, mode == .text {
                    self.publishRefiningSnapshot()
                }
            }
            .store(in: &subscriptions)

        workspace.$audioLevel
            .sink { [weak self, weak workspace] level in
                guard let self, let workspace else { return }
                guard case .recording(let mode) = workspace.captureState, mode == .text else { return }
                self.latestAudioBars = KeyboardBridgeSnapshot.audioBars(fromLevel: level)
                self.publishListeningSnapshot(force: false)
            }
            .store(in: &subscriptions)
    }

    /// 将 `VoxWorkspaceViewModel` 的阶段变化同步给 App Group 快照（测试也可直接驱动）。
    public func syncCaptureState(
        _ state: CaptureSessionState,
        livePreview: String = "",
        streamingRefined: String = "",
        completedText: String = ""
    ) {
        latestLivePreview = livePreview
        latestStreamingRefined = streamingRefined
        let now = nowProvider()

        switch state {
        case .recording(let mode):
            activeCaptureMode = mode
            if mode == .text {
                if isWarmSessionActive {
                    resetIdleTimeoutTimer()
                }
                publishListeningSnapshot(force: true)
            }
        case .transcribing:
            guard activeCaptureMode == .text else { return }
            publishSnapshot(
                KeyboardBridgeSnapshot(
                    sessionID: activeSessionID,
                    phase: .transcribing,
                    audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                    previewText: nonEmpty(latestLivePreview),
                    finalText: nil,
                    deliveryID: nil,
                    errorMessage: nil,
                    hostHeartbeatAt: now,
                    updatedAt: now
                )
            )
        case .refining(let mode):
            activeCaptureMode = mode
            guard mode == .text else { return }
            publishRefiningSnapshot()
        case .completed:
            guard activeCaptureMode == .text else { return }
            let trimmed = completedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                publishSnapshot(
                    KeyboardBridgeSnapshot.idle(
                        sessionID: activeSessionID,
                        hostHeartbeatAt: now,
                        updatedAt: now
                    )
                )
                return
            }
            let deliveryID = UUID()
            pendingDeliveryID = deliveryID
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
            publishSnapshot(
                KeyboardBridgeSnapshot(
                    sessionID: activeSessionID,
                    phase: .readyToInsert,
                    audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                    previewText: trimmed,
                    finalText: trimmed,
                    deliveryID: deliveryID,
                    errorMessage: nil,
                    hostHeartbeatAt: now,
                    updatedAt: now
                )
            )
        case .failed(_, let reason):
            guard activeCaptureMode == .text else { return }
            publishSnapshot(
                KeyboardBridgeSnapshot(
                    sessionID: activeSessionID,
                    phase: .error,
                    audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                    previewText: nil,
                    finalText: nil,
                    deliveryID: nil,
                    errorMessage: reason.isEmpty ? "语音处理失败，请重试" : reason,
                    hostHeartbeatAt: now,
                    updatedAt: now
                )
            )
        case .idle:
            // 若当前正等待键盘消费 readyToInsert，不被随后到来的 idle 覆盖掉待上屏文本。
            if pendingDeliveryID != nil, latestSnapshot.phase == .readyToInsert {
                return
            }
            if latestSnapshot.phase == .listening || latestSnapshot.phase == .transcribing || latestSnapshot.phase == .refining {
                publishSnapshot(
                    KeyboardBridgeSnapshot.idle(
                        sessionID: activeSessionID,
                        hostHeartbeatAt: now,
                        updatedAt: now
                    )
                )
            }
        }
    }

    private func handleWorkspaceCaptureStateChange(
        _ state: CaptureSessionState,
        workspace: VoxWorkspaceViewModel
    ) {
        syncCaptureState(
            state,
            livePreview: workspace.liveTranscription,
            streamingRefined: workspace.streamingRefinedText,
            completedText: workspace.latestCompletedText
        )
    }

    private func publishListeningSnapshot(force: Bool) {
        let now = nowProvider()
        if !force, now.timeIntervalSince(lastAudioPublishAt) < audioThrottleIntervalSeconds {
            return
        }
        lastAudioPublishAt = now
        publishSnapshot(
            KeyboardBridgeSnapshot(
                sessionID: activeSessionID,
                phase: .listening,
                audioBars: latestAudioBars,
                previewText: nonEmpty(latestLivePreview),
                finalText: nil,
                deliveryID: nil,
                errorMessage: nil,
                hostHeartbeatAt: now,
                updatedAt: now
            )
        )
    }

    private func publishRefiningSnapshot() {
        let now = nowProvider()
        let preview = nonEmpty(latestStreamingRefined) ?? nonEmpty(latestLivePreview)
        publishSnapshot(
            KeyboardBridgeSnapshot(
                sessionID: activeSessionID,
                phase: .refining,
                audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                previewText: preview,
                finalText: nil,
                deliveryID: nil,
                errorMessage: nil,
                hostHeartbeatAt: now,
                updatedAt: now
            )
        )
    }

    private func publishHeartbeat() {
        let now = nowProvider()
        let updated = latestSnapshot.withHostHeartbeat(now, updatedAt: now)
        publishSnapshot(updated)
    }

    private func publishSnapshot(_ snapshot: KeyboardBridgeSnapshot) {
        latestSnapshot = snapshot
        if store.writeSnapshot(snapshot) {
            notifications.post(name: KeyboardBridgeConstants.stateChangedNotificationName)
        }
    }

    private func startHeartbeatLoopIfNeeded() {
        guard heartbeatTask == nil else { return }
        let interval = heartbeatIntervalSeconds
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self, self.isWarmSessionActive else { break }
                self.publishHeartbeat()
            }
        }
    }

    private func resetIdleTimeoutTimer() {
        idleTimeoutTask?.cancel()
        let timeout = idleTimeoutSeconds
        idleTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self else { return }
            if !self.captureActions.isRecording() {
                self.deactivateWarmSession()
            } else {
                self.resetIdleTimeoutTimer()
            }
        }
    }

    private func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
