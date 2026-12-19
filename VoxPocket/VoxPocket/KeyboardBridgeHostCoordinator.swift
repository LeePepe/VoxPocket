import Foundation
import Combine
import CoreModels
import KeyboardIPC
import UIShared
import UseCases
#if os(iOS)
import AVFoundation
#endif

#if os(iOS)
/// 基于 `AVAudioSession`（`.playAndRecord` + `.mixWithOthers`）的轻量后台保活平台适配器。
///
/// 配合 `Info.plist` 中既有的 `UIBackgroundModes: audio` 与空闲超时释放，
/// 让主 App 在用户返回宿主 App 后可被自定义键盘零跳转唤醒开麦。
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

    private func startSilentKeepAliveIfNeeded() {
        guard keepAliveEngine == nil else { return }
        let engine = AVAudioEngine()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else { return }
        let source = AVAudioSourceNode(format: format) { _, _, _, audioBufferList -> OSStatus in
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
/// macOS 宿主占位实现，保持跨平台编译与装配一致。
@MainActor
public final class NoopKeyboardWarmAudioSessionManager: KeyboardWarmAudioSessionManaging {
    public private(set) var isWarmActive: Bool = false
    public init() {}
    public func activateWarmSession() { isWarmActive = true }
    public func deactivateWarmSession() { isWarmActive = false }
}
#endif

/// 主 App 壳装配适配器：仅负责把 `VoxWorkspaceViewModel` 与 `DefaultKeyboardBridgeUseCase` 接线并暴露 UI 状态。
///
/// 所有授权策略、状态流转、TTL 清理、去重等业务规则全部归属 `Packages/VoxApplication` 的 `DefaultKeyboardBridgeUseCase`。
@MainActor
public final class KeyboardBridgeHostCoordinator: ObservableObject {
    @Published public private(set) var isKeyboardSessionBannerVisible: Bool = false
    @Published public private(set) var isWarmSessionActive: Bool = false

    private let useCase: DefaultKeyboardBridgeUseCase
    private var subscriptions = Set<AnyCancellable>()

    public init(useCase: DefaultKeyboardBridgeUseCase) {
        self.useCase = useCase
        self.isKeyboardSessionBannerVisible = useCase.isKeyboardSessionBannerVisible
        self.isWarmSessionActive = useCase.isWarmSessionActive
        useCase.onUIStateChanged = { [weak self] in
            guard let self else { return }
            self.isKeyboardSessionBannerVisible = self.useCase.isKeyboardSessionBannerVisible
            self.isWarmSessionActive = self.useCase.isWarmSessionActive
        }
    }

    public func start(observing workspace: VoxWorkspaceViewModel) {
        subscriptions.removeAll()

        workspace.$captureState
            .removeDuplicates()
            .sink { [weak self, weak workspace] state in
                guard let self, let workspace else { return }
                self.useCase.syncCaptureState(
                    state,
                    captureID: workspace.currentCaptureGeneration,
                    livePreview: workspace.liveTranscription,
                    streamingRefined: workspace.streamingRefinedText,
                    completedText: workspace.latestCompletedText
                )
            }
            .store(in: &subscriptions)

        workspace.$liveTranscription
            .removeDuplicates()
            .sink { [weak self, weak workspace] text in
                guard let self, let workspace else { return }
                guard case .recording(let mode) = workspace.captureState, mode == .text else { return }
                self.useCase.syncCaptureState(
                    workspace.captureState,
                    captureID: workspace.currentCaptureGeneration,
                    livePreview: text,
                    streamingRefined: workspace.streamingRefinedText,
                    completedText: workspace.latestCompletedText
                )
            }
            .store(in: &subscriptions)

        workspace.$streamingRefinedText
            .removeDuplicates()
            .sink { [weak self, weak workspace] text in
                guard let self, let workspace else { return }
                guard case .refining(let mode) = workspace.captureState, mode == .text else { return }
                self.useCase.syncCaptureState(
                    workspace.captureState,
                    captureID: workspace.currentCaptureGeneration,
                    livePreview: workspace.liveTranscription,
                    streamingRefined: text,
                    completedText: workspace.latestCompletedText
                )
            }
            .store(in: &subscriptions)

        workspace.$audioLevel
            .sink { [weak self, weak workspace] level in
                guard let self, let workspace else { return }
                let isTextRecording: Bool
                if case .recording(let mode) = workspace.captureState, mode == .text {
                    isTextRecording = true
                } else {
                    isTextRecording = false
                }
                self.useCase.syncAudioLevel(
                    level,
                    captureID: workspace.currentCaptureGeneration,
                    isTextRecording: isTextRecording
                )
            }
            .store(in: &subscriptions)

        useCase.start()
    }

    public func stop() {
        subscriptions.removeAll()
        useCase.stop()
    }

    public func dismissKeyboardSessionBanner() {
        useCase.dismissKeyboardSessionBanner()
    }

    public func handleDeepLink(action: KeyboardSessionAction) async {
        await useCase.handleDeepLink(action: action)
    }

    @discardableResult
    public func authorizeExternalTextCaptureIfKeyboardPresent(captureID: UUID) -> Bool {
        useCase.authorizeExternalTextCaptureIfKeyboardPresent(captureID: captureID)
    }
}
