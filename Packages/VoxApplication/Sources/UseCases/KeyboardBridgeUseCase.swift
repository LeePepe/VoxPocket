import Foundation
import CoreModels
import KeyboardIPC

/// 后台保活音频会话协议（平台实现位于 App 壳，业务用例仅依赖协议）。
@MainActor
public protocol KeyboardWarmAudioSessionManaging: AnyObject {
    var isWarmActive: Bool { get }
    func activateWarmSession()
    func deactivateWarmSession()
}

/// 键盘桥接捕获动作边界（由宿主视图模型或测试双实现注入）。
public struct KeyboardBridgeCaptureActions: Sendable {
    /// 启动一次新的 `.text` 模式捕获；仅当本次确实成功开启全新录音时返回该次捕获的唯一 ID，
    /// 若已有其它录音/处理流程占用或启动失败则返回 `nil`。
    public let startTextCapture: @MainActor @Sendable () async -> UUID?
    /// 停止当前正在进行的捕获。
    public let stopCapture: @MainActor @Sendable () async -> Void
    /// 取消当前正在进行的捕获。
    public let cancelCapture: @MainActor @Sendable () -> Void
    /// 当前是否正处于录音态。
    public let isRecording: @MainActor @Sendable () -> Bool

    public init(
        startTextCapture: @escaping @MainActor @Sendable () async -> UUID?,
        stopCapture: @escaping @MainActor @Sendable () async -> Void,
        cancelCapture: @escaping @MainActor @Sendable () -> Void,
        isRecording: @escaping @MainActor @Sendable () -> Bool
    ) {
        self.startTextCapture = startTextCapture
        self.stopCapture = stopCapture
        self.cancelCapture = cancelCapture
        self.isRecording = isRecording
    }
}

/// 自定义键盘语音协同业务用例协议（应用层契约）。
@MainActor
public protocol KeyboardBridgeUseCase: AnyObject {
    var isKeyboardSessionBannerVisible: Bool { get }
    var isWarmSessionActive: Bool { get }
    var latestSnapshot: KeyboardBridgeSnapshot { get }

    func start()
    func stop()
    func dismissKeyboardSessionBanner()
    func handleDeepLink(action: KeyboardSessionAction) async
    func processIncomingCommandFromStore() async
    func handleCommand(_ command: KeyboardBridgeCommand) async
    func authorizeExternalTextCaptureIfKeyboardPresent(captureID: UUID) -> Bool
    func syncCaptureState(
        _ state: CaptureSessionState,
        captureID: UUID,
        livePreview: String,
        streamingRefined: String,
        completedText: String
    )
    func syncAudioLevel(_ level: Float, captureID: UUID, isTextRecording: Bool)
    func flushPendingPersistence() async
}
