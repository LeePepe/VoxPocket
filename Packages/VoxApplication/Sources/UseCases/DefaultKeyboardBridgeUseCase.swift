import Foundation
import CoreModels
import KeyboardIPC

/// 自定义键盘语音协同默认用例实现（纯业务状态机，归属 `VoxApplication` 层）。
///
/// 核心业务规则：
/// 1. **按 Capture ID 精确授权**：键盘 `startRecording` 或 `voxpocket://keyboardSession?action=start`
///    必须先向 `captureActions.startTextCapture()` 申请开启一次全新的捕获并拿到唯一 `captureID`，
///    仅当启动成功且返回 `captureID` 时才绑定 `authorizedCaptureID = captureID`；
///    若已有私密 App 内捕获正在进行，则 `startTextCapture()` 返回 `nil`，键盘请求被拒绝且绝不接管现有私密捕获。
/// 2. **Action Button 联动策略**：仅当键盘在活跃时间窗内发过心跳/命令且传入的新 `captureID` 确实属于外部 `.text` 捕获时才绑定授权。
/// 3. **非续期 TTL 与宿主定时清理**：`readyToInsert` 携带独立的 `deliveryCreatedAt`，心跳刷新绝不延长 TTL，且宿主定时器与心跳顺带清理双保险擦除过期正文（宪法 IV）。
/// 4. **离主线程持久化**：所有文件读写委托给 `actor KeyboardIPCStore`，主线程零同步 I/O（宪法 III）。
@MainActor
public final class DefaultKeyboardBridgeUseCase: KeyboardBridgeUseCase {
    public private(set) var isKeyboardSessionBannerVisible: Bool = false {
        didSet { onUIStateChanged?() }
    }
    public private(set) var isWarmSessionActive: Bool = false {
        didSet { onUIStateChanged?() }
    }
    public private(set) var latestSnapshot: KeyboardBridgeSnapshot {
        didSet { onUIStateChanged?() }
    }

    public var onUIStateChanged: (@MainActor () -> Void)?

    private let store: KeyboardIPCStore
    private let notifications: any KeyboardNotificationSignaling
    private let warmAudioManager: any KeyboardWarmAudioSessionManaging
    private let captureActions: KeyboardBridgeCaptureActions
    private let idleTimeoutSeconds: TimeInterval
    private let heartbeatIntervalSeconds: TimeInterval
    private let audioThrottleIntervalSeconds: TimeInterval
    private let deliveryTTLSeconds: TimeInterval
    private let previewTTLSeconds: TimeInterval
    private let keyboardPresenceWindowSeconds: TimeInterval
    private let nowProvider: @Sendable () -> Date

    private var commandObserverID: UUID?
    private var processedCommandIDs: Set<UUID> = []
    private var processedCommandOrder: [UUID] = []
    private var isDrainingCommands: Bool = false
    private var needsAnotherCommandDrain: Bool = false
    private var activeSessionID = UUID()
    private var activeCaptureMode: CaptureMode = .text
    /// 绑定到本次键盘交付的唯一捕获 ID；与其它任何未授权捕获 ID 均不匹配。
    private var authorizedCaptureID: UUID?
    private var lastKeyboardActivityAt: Date?
    private var lastAudioPublishAt: Date = .distantPast
    private var latestLivePreview: String = ""
    private var latestStreamingRefined: String = ""
    private var latestAudioBars: [Double] = KeyboardBridgeSnapshot.zeroAudioBars
    private var pendingDeliveryID: UUID?
    private var heartbeatTask: Task<Void, Never>?
    private var idleTimeoutTask: Task<Void, Never>?
    private var deliveryExpiryTask: Task<Void, Never>?
    private var pendingPublishTask: Task<Void, Never>?

    public init(
        store: KeyboardIPCStore = .appGroupStore(),
        notifications: any KeyboardNotificationSignaling = DarwinNotificationBridge.shared,
        warmAudioManager: any KeyboardWarmAudioSessionManaging,
        captureActions: KeyboardBridgeCaptureActions,
        idleTimeoutSeconds: TimeInterval = KeyboardBridgeConstants.defaultWarmSessionIdleTimeout,
        heartbeatIntervalSeconds: TimeInterval = 3.0,
        audioThrottleIntervalSeconds: TimeInterval = 0.08,
        deliveryTTLSeconds: TimeInterval = KeyboardBridgeConstants.defaultDeliveryTTL,
        previewTTLSeconds: TimeInterval = KeyboardBridgeConstants.defaultSensitivePreviewTTL,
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
        self.previewTTLSeconds = max(0.05, previewTTLSeconds)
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

    public func start() {
        let now = nowProvider()
        let deliveryTTL = deliveryTTLSeconds
        let previewTTL = previewTTLSeconds
        Task { [store] in
            // 主 App 启动恢复：清除上次进程异常退出残留的活跃阶段敏感预览文本及已过期交付。
            _ = await store.purgeExpiredSensitiveContentIfNeeded(
                now: now,
                deliveryMaxAge: deliveryTTL,
                previewMaxAge: previewTTL,
                recoverAbandonedActiveSession: true
            )
            _ = await store.purgeExpiredCommandsIfNeeded(now: now, maxAge: deliveryTTL)
        }
        if commandObserverID == nil {
            commandObserverID = notifications.observe(name: KeyboardBridgeConstants.commandNotificationName) { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.processIncomingCommandFromStore()
                }
            }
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
        authorizedCaptureID = nil
        deactivateWarmSession()
    }

    public func dismissKeyboardSessionBanner() {
        isKeyboardSessionBannerVisible = false
    }

    public func flushPendingPersistence() async {
        await pendingPublishTask?.value
    }

    public func handleDeepLink(action: KeyboardSessionAction) async {
        lastKeyboardActivityAt = nowProvider()
        activateWarmSession(showBanner: true)
        switch action {
        case .warm:
            await publishHeartbeatNow()
        case .start:
            await requestStartKeyboardCapture()
        }
    }

    @discardableResult
    public func authorizeExternalTextCaptureIfKeyboardPresent(captureID: UUID) -> Bool {
        guard isKeyboardRecentlyActive() else { return false }
        activeSessionID = UUID()
        activeCaptureMode = .text
        authorizedCaptureID = captureID
        return true
    }

    public func processIncomingCommandFromStore() async {
        if isDrainingCommands {
            needsAnotherCommandDrain = true
            return
        }
        isDrainingCommands = true
        defer { isDrainingCommands = false }

        var shouldContinue = true
        while shouldContinue {
            needsAnotherCommandDrain = false
            let pending = await store.readPendingCommands()
            for command in pending {
                await handleCommand(command)
            }
            if needsAnotherCommandDrain {
                shouldContinue = true
            } else {
                let remaining = await store.readPendingCommands()
                shouldContinue = !remaining.isEmpty
            }
        }
    }

    public func handleCommand(_ command: KeyboardBridgeCommand) async {
        if processedCommandIDs.contains(command.id) {
            await store.acknowledgeCommand(id: command.id)
            return
        }
        recordProcessedCommandID(command.id)
        lastKeyboardActivityAt = nowProvider()

        await executeCommand(command)
        // 在函数返回前按该指令 ID 精确确认删除，保证队列中后续新入队的指令完全不受影响。
        await store.acknowledgeCommand(id: command.id)
    }

    private func executeCommand(_ command: KeyboardBridgeCommand) async {
        switch command.kind {
        case .ping:
            await publishHeartbeatNow()
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
        case .startRecording:
            activateWarmSession(showBanner: false)
            await requestStartKeyboardCapture()
        case .stopRecording:
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
            // 仅允许键盘停止它自己授权持有的捕获，避免误停主 App 内私密录音。
            guard authorizedCaptureID != nil, captureActions.isRecording() else { return }
            await captureActions.stopCapture()
        case .cancelRecording:
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
            guard authorizedCaptureID != nil else { return }
            authorizedCaptureID = nil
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

    public func syncAudioLevel(_ level: Float, captureID: UUID, isTextRecording: Bool) {
        guard isTextRecording, authorizedCaptureID == captureID else { return }
        latestAudioBars = KeyboardBridgeSnapshot.audioBars(fromLevel: level)
        schedulePublishListeningSnapshot(force: false)
    }

    public func syncCaptureState(
        _ state: CaptureSessionState,
        captureID: UUID,
        livePreview: String = "",
        streamingRefined: String = "",
        completedText: String = ""
    ) {
        // 严格隔离：只同步与 `authorizedCaptureID` 完全匹配的捕获，绝不把其它私密捕获写入 App Group。
        guard authorizedCaptureID == captureID else { return }

        latestLivePreview = livePreview
        latestStreamingRefined = streamingRefined
        let now = nowProvider()

        switch state {
        case .recording(let mode):
            activeCaptureMode = mode
            guard mode == .text else {
                authorizedCaptureID = nil
                return
            }
            if isWarmSessionActive {
                resetIdleTimeoutTimer()
            }
            schedulePublishListeningSnapshot(force: true)
        case .transcribing:
            guard activeCaptureMode == .text else { return }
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
            guard mode == .text else { return }
            schedulePublishRefiningSnapshot()
        case .completed:
            authorizedCaptureID = nil
            guard activeCaptureMode == .text else { return }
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
            authorizedCaptureID = nil
            guard activeCaptureMode == .text else { return }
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
            authorizedCaptureID = nil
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

    // MARK: - Private Helpers

    /// 启动键盘专属捕获：绝不先授权再调用 start；必须先确认开启新捕获成功并拿到 `captureID` 后才绑定授权。
    private func requestStartKeyboardCapture() async {
        guard !captureActions.isRecording() else {
            await publishBusyRejectionError()
            return
        }
        guard let startedCaptureID = await captureActions.startTextCapture() else {
            await publishBusyRejectionError()
            return
        }
        activeSessionID = UUID()
        activeCaptureMode = .text
        authorizedCaptureID = startedCaptureID
        latestLivePreview = ""
        latestStreamingRefined = ""
        latestAudioBars = KeyboardBridgeSnapshot.zeroAudioBars
        pendingDeliveryID = nil
        deliveryExpiryTask?.cancel()
        deliveryExpiryTask = nil
        await publishSnapshotNow(
            KeyboardBridgeSnapshot(
                sessionID: activeSessionID,
                phase: .listening,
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
    }

    private func publishBusyRejectionError() async {
        let now = nowProvider()
        await publishSnapshotNow(
            KeyboardBridgeSnapshot(
                sessionID: activeSessionID,
                phase: .error,
                audioBars: KeyboardBridgeSnapshot.zeroAudioBars,
                previewText: nil,
                finalText: nil,
                deliveryID: nil,
                deliveryCreatedAt: nil,
                errorMessage: "主 App 正在处理其它录音，请稍后再试",
                hostHeartbeatAt: now,
                updatedAt: now
            )
        )
    }

    private func activateWarmSession(showBanner: Bool) {
        warmAudioManager.activateWarmSession()
        isWarmSessionActive = warmAudioManager.isWarmActive
        if showBanner {
            isKeyboardSessionBannerVisible = true
        }
        schedulePublishHeartbeat()
        startHeartbeatLoopIfNeeded()
        resetIdleTimeoutTimer()
    }

    private func deactivateWarmSession() {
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
        if latestSnapshot.hasExpiredSensitiveContent(
            now: now,
            deliveryMaxAge: deliveryTTLSeconds,
            previewMaxAge: previewTTLSeconds
        ) {
            pendingDeliveryID = nil
            deliveryExpiryTask?.cancel()
            deliveryExpiryTask = nil
            return latestSnapshot
                .clearingSensitiveContent(preservingHeartbeat: true, now: now)
                .withHostHeartbeat(now, updatedAt: now)
        }
        return latestSnapshot.withHostHeartbeat(now, updatedAt: now)
    }

    private func recordProcessedCommandID(_ id: UUID) {
        processedCommandIDs.insert(id)
        processedCommandOrder.append(id)
        let maxTracked = 128
        if processedCommandOrder.count > maxTracked {
            let evicted = processedCommandOrder.removeFirst()
            processedCommandIDs.remove(evicted)
        }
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
