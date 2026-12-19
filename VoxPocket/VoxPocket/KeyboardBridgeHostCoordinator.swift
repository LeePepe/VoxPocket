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
/// 2. 仅当本次录音明确属于已激活的键盘交付请求（键盘触发 `startRecording`、`voxpocket://keyboardSession?action=start`，或键盘处于活跃连接态时的快捷语音录入）时，才将实时预览与最终文本发布到 App Group 快照，严防普通 App 内录入误泄至第三方输入框；
/// 3. 所有 App Group 文件读写全部通过 `actor KeyboardIPCStore` 异步串行执行，严禁主线程同步 I/O（宪法 III）；
/// 4. 使用独立不可续期的 `deliveryCreatedAt` 与宿主动时清理器确保 `readyToInsert` 文本在 ack 或 TTL 到期后必定被清除（宪法 IV）。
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
    private let deliveryTTLSeconds: TimeInterval
    private let keyboardPresenceWindowSeconds: TimeInterval
    private let nowProvider: @Sendable () -> Date

    private var commandObserverID: UUID?
    private var lastProcessedCommandID: UUID?
    private var activeSessionID = UUID()
    private var activeCaptureMode: CaptureMode = .text
    /// 显式绑定到键盘交付的捕获标记：只有键盘发起或键盘活跃挂载期间的 `.text` 捕获才会发布给键盘。
    private var isCaptureAuthorizedForKeyboardDelivery: Bool = false
    /// 最近一次收到键盘扩展活跃信号（ping / start / ack）的时间戳，用于判定 Action Button 录入时键盘是否正挂载。
    private var lastKeyboardActivityAt: Date?
    private var lastAudioPublishAt: Date = .distantPast
    private var latestLivePreview: String = ""
    private var latestStreamingRefined: String = ""
    private var latestAudioBars: [Double] = KeyboardBridgeSnapshot.zeroAudioBars
    private var pendingDeliveryID: UUID?
    private var subscriptions = Set<AnyCancellable>()
    private var heartbeatTask: Task<Void, Never>?
    private var idleTimeoutTask: Task<Void, Never>?
    private var deliveryExpiryTask: Task<Void, Never>?
    private var pendingPublishTask: Task<Void, Never>?

    public init(
        store: KeyboardIPCStore = .appGroupStore(),
        notifications: any KeyboardNotificationSignaling = DarwinNotificationBridge.shared,
        warmAudioManager: any KeyboardWarmAudioSessionManaging,
        captureActions: CaptureActions,
        idleTimeoutSeconds: TimeInterval = KeyboardBridgeConstants.defaultWarmSessionIdleTimeout,
        heartbeatIntervalSeconds: TimeInterval = 3.0,
        audioThrottleIntervalSeconds: TimeInterval = 0.08,
        deliveryTTLSeconds: TimeInterval = KeyboardBridgeConstants.defaultDeliveryTTL,
        keyboardPresenceWindowSeconds: TimeInterval = 15.0,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.notifications = notifications
        self.warmAudioManager = warmAudioManager
        self.captureActions = captureActions
        self.idleTimeoutSeconds = max(1.0, idleTimeoutSeconds)
        self.heartbeatIntervalSeconds = max(0.5, heartbeatIntervalSeconds)
        self.audioThrottleIntervalSeconds = max(0.01, audioThrottleIntervalSeconds)
        self.deliveryTTLSeconds = max(0.05, deliveryTTLSeconds)
        self.keyboardPresenceWindowSeconds = max(1.0, keyboardPresenceWindowSeconds)
        self.nowProvider = nowProvider
        self.latestSnapshot = .idle(sessionID: activeSessionID, hostHeartbeatAt: nil, updatedAt: nowProvider())
    }

    deinit {
        if let commandObserverID {
            notifications.removeObserver(id: commandObserverID)
        }
        heartbeatTask?.cancel()
        idleTimeoutTask?.cancel()
        deliveryExpiryTask?.cancel()
        pendingPublishTask?.cancel()
    }

    /// 绑定 `VoxWorkspaceViewModel` 并开始监听键盘 Darwin Notification 指令。
    public func start(observing workspace: VoxWorkspaceViewModel? = nil) {
        let now = nowProvider()
        let ttl = deliveryTTLSeconds
        Task { [store] in
            _ = await store.purgeExpiredDeliveryIfNeeded(now: now, maxAge: ttl)
        }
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
        schedulePublishHeartbeat()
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
        deliveryExpiryTask?.cancel()
        deliveryExpiryTask = nil
        isCaptureAuthorizedForKeyboardDelivery = false
        deactivateWarmSession()
    }

    public func dismissKeyboardSessionBanner() {
        isKeyboardSessionBannerVisible = false
    }

    /// 等待所有挂起的异步快照持久化完成（主要供单元测试确定性断言）。
    public func flushPendingPersistence() async {
        await pendingPublishTask?.value
    }

    /// 响应 `voxpocket://keyboardSession?action=start|warm` Deep Link。
    public func handleDeepLink(action: KeyboardSessionAction) async {
        lastKeyboardActivityAt = nowProvider()
        activateWarmSession(showBanner: true)
        switch action {
        case .warm:
            await publishHeartbeatNow()
        case .start:
            activeSessionID = UUID()
            activeCaptureMode = .text
            isCaptureAuthorizedForKeyboardDelivery = true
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
        schedulePublishHeartbeat()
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

    /// 当用户通过 Action Button / 快捷指令启动 `.text` 录入时调用：
    /// 仅当键盘最近活跃挂载时才授权此次捕获结果自动上屏到键盘。
    public func authorizeExternalTextCaptureIfKeyboardPresent() {
        guard isKeyboardRecentlyActive() else { return }
        activeSessionID = UUID()
        activeCaptureMode = .text
        isCaptureAuthorizedForKeyboardDelivery = true
    }

    /// 主动从共享存储拉取并处理最新键盘指令（用于 Darwin Notification 回调与单元测试）。
    public func processIncomingCommandFromStore() async {
        guard let command = await store.readCommand() else { return }
        await handleCommand(command)
    }

    public func handleCommand(_ command: KeyboardBridgeCommand) async {
        guard command.id != lastProcessedCommandID else { return }
        lastProcessedCommandID = command.id
        await store.clearCommand()
        lastKeyboardActivityAt = nowProvider()

        switch command.kind {
        case .ping:
            await publishHeartbeatNow()
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
        case .startRecording:
            activateWarmSession(showBanner: false)
            activeSessionID = UUID()
            activeCaptureMode = .text
            isCaptureAuthorizedForKeyboardDelivery = true
            latestLivePreview = ""
            latestStreamingRefined = ""
            latestAudioBars = KeyboardBridgeSnapshot.zeroAudioBars
            pendingDeliveryID = nil
            deliveryExpiryTask?.cancel()
            deliveryExpiryTask = nil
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
            isCaptureAuthorizedForKeyboardDelivery = false
            captureActions.cancelCapture()
            await publishSnapshotNow(
                KeyboardBridgeSnapshot(
                    sessionID: activeSessionID,
                    phase: .idle,
                    audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                    previewText: nil,
                    finalText: nil,
                    deliveryID: nil,
                    deliveryCreatedAt: nil,
                    errorMessage: nil,
                    hostHeartbeatAt: nowProvider(),
                    updatedAt: nowProvider()
                )
            )
        case .ackDelivery(let deliveryID):
            if pendingDeliveryID == nil || pendingDeliveryID == deliveryID || latestSnapshot.deliveryID == deliveryID {
                pendingDeliveryID = nil
                deliveryExpiryTask?.cancel()
                deliveryExpiryTask = nil
                let now = nowProvider()
                await publishSnapshotNow(latestSnapshot.clearingDelivery(preservingHeartbeat: true, now: now))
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
                if self.isCaptureAuthorizedForKeyboardDelivery,
                   case .recording(let mode) = workspace.captureState, mode == .text {
                    self.schedulePublishListeningSnapshot(force: true)
                }
            }
            .store(in: &subscriptions)

        workspace.$streamingRefinedText
            .removeDuplicates()
            .sink { [weak self, weak workspace] text in
                guard let self, let workspace else { return }
                self.latestStreamingRefined = text
                if self.isCaptureAuthorizedForKeyboardDelivery,
                   case .refining(let mode) = workspace.captureState, mode == .text {
                    self.schedulePublishRefiningSnapshot()
                }
            }
            .store(in: &subscriptions)

        workspace.$audioLevel
            .sink { [weak self, weak workspace] level in
                guard let self, let workspace else { return }
                guard self.isCaptureAuthorizedForKeyboardDelivery,
                      case .recording(let mode) = workspace.captureState, mode == .text else { return }
                self.latestAudioBars = KeyboardBridgeSnapshot.audioBars(fromLevel: level)
                self.schedulePublishListeningSnapshot(force: false)
            }
            .store(in: &subscriptions)
    }

    /// 将 `VoxWorkspaceViewModel` 的阶段变化同步给 App Group 快照（测试也可直接驱动）。
    ///
    /// 仅当本次捕获被明确授权给键盘交付（`isCaptureAuthorizedForKeyboardDelivery == true`）时，
    /// 才写入实时预览或 `readyToInsert` 文本；普通主 App 内录音严禁泄漏到键盘扩展。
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
            guard mode == .text, isCaptureAuthorizedForKeyboardDelivery else {
                isCaptureAuthorizedForKeyboardDelivery = false
                return
            }
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
            schedulePublishListeningSnapshot(force: true)
        case .transcribing:
            guard activeCaptureMode == .text, isCaptureAuthorizedForKeyboardDelivery else { return }
            schedulePublishSnapshot(
                KeyboardBridgeSnapshot(
                    sessionID: activeSessionID,
                    phase: .transcribing,
                    audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                    previewText: nonEmpty(latestLivePreview),
                    finalText: nil,
                    deliveryID: nil,
                    deliveryCreatedAt: nil,
                    errorMessage: nil,
                    hostHeartbeatAt: now,
                    updatedAt: now
                )
            )
        case .refining(let mode):
            activeCaptureMode = mode
            guard mode == .text, isCaptureAuthorizedForKeyboardDelivery else { return }
            schedulePublishRefiningSnapshot()
        case .completed:
            let authorized = isCaptureAuthorizedForKeyboardDelivery
            isCaptureAuthorizedForKeyboardDelivery = false
            guard activeCaptureMode == .text, authorized else { return }
            let trimmed = completedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                schedulePublishSnapshot(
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
            let readySnapshot = KeyboardBridgeSnapshot(
                sessionID: activeSessionID,
                phase: .readyToInsert,
                audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                previewText: trimmed,
                finalText: trimmed,
                deliveryID: deliveryID,
                deliveryCreatedAt: now,
                errorMessage: nil,
                hostHeartbeatAt: now,
                updatedAt: now
            )
            schedulePublishSnapshot(readySnapshot)
            scheduleDeliveryExpiryTimer(for: deliveryID)
        case .failed(_, let reason):
            let authorized = isCaptureAuthorizedForKeyboardDelivery
            isCaptureAuthorizedForKeyboardDelivery = false
            guard activeCaptureMode == .text, authorized else { return }
            schedulePublishSnapshot(
                KeyboardBridgeSnapshot(
                    sessionID: activeSessionID,
                    phase: .error,
                    audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                    previewText: nil,
                    finalText: nil,
                    deliveryID: nil,
                    deliveryCreatedAt: nil,
                    errorMessage: reason.isEmpty ? "语音处理失败，请重试" : reason,
                    hostHeartbeatAt: now,
                    updatedAt: now
                )
            )
        case .idle:
            isCaptureAuthorizedForKeyboardDelivery = false
            // 若当前正等待键盘消费 readyToInsert，不被随后到来的 idle 覆盖掉待上屏文本。
            if pendingDeliveryID != nil, latestSnapshot.phase == .readyToInsert {
                return
            }
            if latestSnapshot.phase == .listening || latestSnapshot.phase == .transcribing || latestSnapshot.phase == .refining {
                schedulePublishSnapshot(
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

    private func isKeyboardRecentlyActive() -> Bool {
        guard let lastKeyboardActivityAt else { return false }
        let age = nowProvider().timeIntervalSince(lastKeyboardActivityAt)
        return age >= -5.0 && age <= keyboardPresenceWindowSeconds
    }

    private func schedulePublishListeningSnapshot(force: Bool) {
        let now = nowProvider()
        if !force, now.timeIntervalSince(lastAudioPublishAt) < audioThrottleIntervalSeconds {
            return
        }
        lastAudioPublishAt = now
        schedulePublishSnapshot(
            KeyboardBridgeSnapshot(
                sessionID: activeSessionID,
                phase: .listening,
                audioBars: latestAudioBars,
                previewText: nonEmpty(latestLivePreview),
                finalText: nil,
                deliveryID: nil,
                deliveryCreatedAt: nil,
                errorMessage: nil,
                hostHeartbeatAt: now,
                updatedAt: now
            )
        )
    }

    private func schedulePublishRefiningSnapshot() {
        let now = nowProvider()
        let preview = nonEmpty(latestStreamingRefined) ?? nonEmpty(latestLivePreview)
        schedulePublishSnapshot(
            KeyboardBridgeSnapshot(
                sessionID: activeSessionID,
                phase: .refining,
                audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                previewText: preview,
                finalText: nil,
                deliveryID: nil,
                deliveryCreatedAt: nil,
                errorMessage: nil,
                hostHeartbeatAt: now,
                updatedAt: now
            )
        )
    }

    private func nextHeartbeatSnapshot(now: Date) -> KeyboardBridgeSnapshot {
        // 如果待交付文本在心跳时刻已过期，顺带将其清除，防止心跳续期或滞留敏感正文。
        if latestSnapshot.isDeliveryExpired(now: now, maxAge: deliveryTTLSeconds) {
            pendingDeliveryID = nil
            deliveryExpiryTask?.cancel()
            deliveryExpiryTask = nil
            return latestSnapshot
                .clearingDelivery(preservingHeartbeat: true, now: now)
                .withHostHeartbeat(now, updatedAt: now)
        }
        return latestSnapshot.withHostHeartbeat(now, updatedAt: now)
    }

    private func schedulePublishHeartbeat() {
        let now = nowProvider()
        schedulePublishSnapshot(nextHeartbeatSnapshot(now: now))
    }

    private func publishHeartbeatNow() async {
        let now = nowProvider()
        await publishSnapshotNow(nextHeartbeatSnapshot(now: now))
    }

    private func schedulePublishSnapshot(_ snapshot: KeyboardBridgeSnapshot) {
        latestSnapshot = snapshot
        let previous = pendingPublishTask
        let store = self.store
        let notifications = self.notifications
        pendingPublishTask = Task {
            await previous?.value
            if await store.writeSnapshot(snapshot) {
                notifications.post(name: KeyboardBridgeConstants.stateChangedNotificationName)
            }
        }
    }

    private func publishSnapshotNow(_ snapshot: KeyboardBridgeSnapshot) async {
        schedulePublishSnapshot(snapshot)
        await pendingPublishTask?.value
    }

    private func scheduleDeliveryExpiryTimer(for deliveryID: UUID) {
        deliveryExpiryTask?.cancel()
        let ttl = deliveryTTLSeconds
        deliveryExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(ttl))
            guard !Task.isCancelled, let self else { return }
            guard self.pendingDeliveryID == deliveryID,
                  self.latestSnapshot.phase == .readyToInsert,
                  self.latestSnapshot.deliveryID == deliveryID else { return }
            self.pendingDeliveryID = nil
            let now = self.nowProvider()
            await self.publishSnapshotNow(self.latestSnapshot.clearingDelivery(preservingHeartbeat: true, now: now))
        }
    }

    private func startHeartbeatLoopIfNeeded() {
        guard heartbeatTask == nil else { return }
        let interval = heartbeatIntervalSeconds
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self, self.isWarmSessionActive else { break }
                self.schedulePublishHeartbeat()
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
