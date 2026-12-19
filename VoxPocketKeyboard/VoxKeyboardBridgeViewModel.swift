import Foundation
import Combine
import KeyboardIPC
import UIKit

/// 自定义语音键盘的轻量化 `@MainActor` 状态机与 IPC 驱动层。
///
/// 仅依赖 `KeyboardIPC`（无 WhisperKit/LokiKit/VoxPresentation 依赖），严控键盘扩展 ~48MB 内存上限。
/// 所有 App Group 文件读写均经 `actor KeyboardIPCStore` 异步离主线程执行（宪法 III）。
/// 隐私（宪法 IV）：严禁在日志或控制台输出任何转写/预览/上屏文本。
@MainActor
final class VoxKeyboardBridgeViewModel: ObservableObject {
    @Published private(set) var snapshot: KeyboardBridgeSnapshot = .idle()
    @Published private(set) var hasFullAccess: Bool = false
    @Published private(set) var needsInputModeSwitchKey: Bool = false
    @Published private(set) var returnKeyLabel: String = "换行"
    @Published private(set) var isConnectingHost: Bool = false
    @Published private(set) var justInsertedFeedback: Bool = false
    @Published private(set) var localErrorHint: String?

    private let store: KeyboardIPCStore
    private let notifications: any KeyboardNotificationSignaling
    private let onInsertText: (String) -> Void
    private let onDeleteBackward: () -> Void
    private let onAdvanceInputMode: () -> Void
    private let onOpenHostURL: (URL) -> Bool

    private var stateObserverID: UUID?
    private var deliveryConsumer = KeyboardDeliveryConsumer()
    private var pendingStartTask: Task<Void, Never>?
    private var feedbackClearTask: Task<Void, Never>?
    private var deleteRepeatTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?

    init(
        store: KeyboardIPCStore = .appGroupStore(),
        notifications: any KeyboardNotificationSignaling = DarwinNotificationBridge.shared,
        onInsertText: @escaping (String) -> Void,
        onDeleteBackward: @escaping () -> Void,
        onAdvanceInputMode: @escaping () -> Void,
        onOpenHostURL: @escaping (URL) -> Bool
    ) {
        self.store = store
        self.notifications = notifications
        self.onInsertText = onInsertText
        self.onDeleteBackward = onDeleteBackward
        self.onAdvanceInputMode = onAdvanceInputMode
        self.onOpenHostURL = onOpenHostURL
    }

    deinit {
        if let stateObserverID {
            notifications.removeObserver(id: stateObserverID)
        }
        pendingStartTask?.cancel()
        feedbackClearTask?.cancel()
        deleteRepeatTask?.cancel()
        refreshTask?.cancel()
    }

    var isHostConnected: Bool {
        hasFullAccess && snapshot.isHostHeartbeatFresh()
    }

    var isRecording: Bool {
        snapshot.phase == .listening
    }

    var isProcessing: Bool {
        snapshot.phase == .transcribing || snapshot.phase == .refining
    }

    var statusLabel: String {
        if !hasFullAccess {
            return "未开启完全访问"
        }
        if justInsertedFeedback {
            return "✓ 已上屏"
        }
        if isConnectingHost {
            return "正在连接 VoxPocket…"
        }
        if let localErrorHint, !localErrorHint.isEmpty {
            return localErrorHint
        }
        switch snapshot.phase {
        case .idle:
            return isHostConnected ? "已连接 · 点麦克风说话" : "未连接 · 点麦克风自动唤醒"
        case .listening:
            return "正在聆听…"
        case .transcribing:
            return "转写中…"
        case .refining:
            return "AI 润色中…"
        case .readyToInsert:
            return "✓ 已上屏"
        case .error:
            return snapshot.errorMessage ?? "语音识别失败，请重试"
        }
    }

    var displayPreviewText: String? {
        guard hasFullAccess else { return nil }
        if let preview = snapshot.previewText?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return preview
        }
        return nil
    }

    func updateEnvironment(
        hasFullAccess: Bool,
        needsInputModeSwitchKey: Bool,
        returnKeyType: UIReturnKeyType
    ) {
        self.hasFullAccess = hasFullAccess
        self.needsInputModeSwitchKey = needsInputModeSwitchKey
        self.returnKeyLabel = Self.label(for: returnKeyType)
        if hasFullAccess {
            scheduleRefresh()
        }
    }

    func startObserving() {
        guard stateObserverID == nil else {
            scheduleRefresh()
            return
        }
        stateObserverID = notifications.observe(name: KeyboardBridgeConstants.stateChangedNotificationName) { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleRefresh()
            }
        }
        scheduleRefresh()
        if hasFullAccess {
            sendCommand(.ping)
        }
    }

    func stopObserving() {
        if let stateObserverID {
            notifications.removeObserver(id: stateObserverID)
            self.stateObserverID = nil
        }
        pendingStartTask?.cancel()
        pendingStartTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        stopContinuousDelete()
    }

    func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            await self?.refreshFromStoreAndConsumeIfNeeded()
        }
    }

    func refreshFromStoreAndConsumeIfNeeded() async {
        guard hasFullAccess else { return }
        _ = await store.purgeExpiredSensitiveContentIfNeeded()
        guard !Task.isCancelled, let latest = await store.readSnapshot() else { return }
        snapshot = latest
        if latest.phase != .error {
            localErrorHint = nil
        }
        let result = deliveryConsumer.evaluate(snapshot: latest)
        guard result.didConsume,
              let deliveryID = result.deliveryID,
              let textToInsert = result.textToInsert else {
            return
        }
        deliveryConsumer = result.consumer
        onInsertText(textToInsert)
        sendCommand(.ackDelivery(deliveryID: deliveryID))
        snapshot = latest.clearingDelivery(preservingHeartbeat: true)
        showInsertedFeedbackBriefly()
    }

    /// 主麦克风按钮交互：
    /// - 正在录音时 -> 发送 `stopRecording`；
    /// - 空闲/错误且主 App 心跳新鲜 -> 直接发 `startRecording` 零跳转后台开麦；
    /// - 心跳过期 -> 先 ping 等待 300ms；收到主 App 心跳响应则无缝开麦，否则 URL Scheme 首跳主 App 建连。
    func handlePrimaryVoiceButtonTap() {
        guard hasFullAccess else {
            localErrorHint = "请在系统设置开启「允许完全访问」"
            return
        }
        guard !isProcessing else { return }
        localErrorHint = nil

        if isRecording {
            sendCommand(.stopRecording)
            return
        }

        pendingStartTask?.cancel()
        pendingStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshFromStoreAndConsumeIfNeeded()
            guard !Task.isCancelled else { return }
            if self.snapshot.isHostHeartbeatFresh() {
                self.sendCommand(.startRecording)
                return
            }

            self.isConnectingHost = true
            defer { self.isConnectingHost = false }
            let pingStartedAt = Date()
            self.sendCommand(.ping)

            let stepNs: UInt64 = 30_000_000
            let maxIterations = max(1, Int(KeyboardBridgeConstants.defaultPingTimeoutMilliseconds / 30))
            for _ in 0..<maxIterations {
                try? await Task.sleep(nanoseconds: stepNs)
                guard !Task.isCancelled else { return }
                await self.refreshFromStoreAndConsumeIfNeeded()
                if let heartbeat = self.snapshot.hostHeartbeatAt,
                   heartbeat >= pingStartedAt.addingTimeInterval(-1.0),
                   self.snapshot.isHostHeartbeatFresh() {
                    self.sendCommand(.startRecording)
                    return
                }
            }
            guard !Task.isCancelled else { return }
            self.launchHostAppForWarmSession()
        }
    }

    func handleCancelRecordingTap() {
        guard hasFullAccess else { return }
        pendingStartTask?.cancel()
        isConnectingHost = false
        sendCommand(.cancelRecording)
    }

    func handleSpaceTap() {
        onInsertText(" ")
    }

    func handleReturnTap() {
        onInsertText("\n")
    }

    func handleDeleteTap() {
        onDeleteBackward()
    }

    func beginContinuousDelete() {
        stopContinuousDelete()
        deleteRepeatTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 320_000_000)
            while !Task.isCancelled {
                self?.onDeleteBackward()
                try? await Task.sleep(nanoseconds: 75_000_000)
            }
        }
    }

    func stopContinuousDelete() {
        deleteRepeatTask?.cancel()
        deleteRepeatTask = nil
    }

    func handleNextKeyboardTap() {
        onAdvanceInputMode()
    }

    private func sendCommand(_ kind: KeyboardBridgeCommandKind) {
        let command = KeyboardBridgeCommand(kind: kind)
        let store = self.store
        let notifications = self.notifications
        Task {
            if await store.enqueueCommand(command) {
                notifications.post(name: KeyboardBridgeConstants.commandNotificationName)
            }
        }
    }

    private func launchHostAppForWarmSession() {
        guard let url = KeyboardBridgeConstants.keyboardSessionURL(action: "start") else { return }
        let opened = onOpenHostURL(url)
        if !opened {
            localErrorHint = "请先打开 VoxPocket 建立语音会话"
        }
    }

    private func showInsertedFeedbackBriefly() {
        feedbackClearTask?.cancel()
        justInsertedFeedback = true
        feedbackClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            self?.justInsertedFeedback = false
        }
    }

    private static func label(for returnKeyType: UIReturnKeyType) -> String {
        switch returnKeyType {
        case .send: return "发送"
        case .search: return "搜索"
        case .go: return "前往"
        case .done: return "完成"
        case .next: return "下一项"
        case .join: return "加入"
        case .continue: return "继续"
        default: return "换行"
        }
    }
}
