import VoxRefine
import VoxKitBridge
#if os(macOS)
import Foundation
import Synchronization
import Combine
import CoreModels
import VoxLLM
import UseCases
import PlatformAdapters
import UIShared
import LokiKit
import VoxSpeech
import Persistence

/// 录音开始前的提示音/提示动画完成边界。
public protocol QuickRecordingCueCompleting: Sendable {
    func waitForCompletion() async
}

/// 默认不插入提示音等待，保持既有录音启动时序。
public struct NoopQuickRecordingCueCompletion: QuickRecordingCueCompleting {
    public init() {}

    public func waitForCompletion() async {}
}

/// 快速录音 ViewModel
///
/// 轻量级 ViewModel，用于快速录音流程：
/// 按下开始录音 → 抬起停止 → LLM 优化 → 复制粘贴 → 完成
@MainActor
public final class QuickRecordingViewModel: ObservableObject {

    // MARK: - 依赖

    private let recordingUseCase: RecordingUseCase
    private let transcriptionUseCase: TranscriptionUseCase
    private let refinementUseCase: RefinementUseCase
    private let clipboardService: ClipboardService
    private let streamingCoordinator: (any StreamingInputCoordinator)?
    private let autoRefinementGate: AutoRefinementGate
    private let logger: Logger
    private let telemetryService: (any TelemetryService)?
    private let accessibilityService: (any AccessibilityService)?
    private let dictionaryUseCase: (any VoiceDictionaryUseCase)?
    private let muteGuard: (any SystemAudioMuteGuarding)?
    private let cueCompletion: any QuickRecordingCueCompleting
    private let deadlineScheduler: any QuickRecordingDeadlineScheduling
    private let releaseTimeout: Duration
    private let timingStore: PipelineTimingStore?
    private let providerLabelsProvider: (@MainActor @Sendable () -> (asr: String?, llm: String?))?
    private var frontmostApplication: FocusedApplicationIdentity?
    private var pressTimeContext: FocusedContextSnapshot?
    private let requiresFocusedApplicationValidation: Bool

    private var cancellables = Set<AnyCancellable>()
    private var streamingTask: Task<Void, Never>?
    private let postPasteObservation: (any PostPasteEditObservationUseCase)?

    // MARK: - 计时

    private var sessionStartTime: Date?
    private var recordingStopTime: Date?
    private var recordingStopInstant: ContinuousClock.Instant?
    private var transcriptionEndTime: Date?
    private var currentSessionAsrDurationMs: Int?
    private var currentSessionRefinementDurationMs: Int?
    private var hasRecordedTimingForSession: Bool = false

    // MARK: - Published 状态

    @Published public var recorderStatus: RecorderStatus = .idle
    @Published public var liveTranscription: String = ""
    @Published public var refinedText: String = ""
    @Published public var errorMessage: String?
    /// 录音中后台流式润色是否正在进行或已产出改写；用于浮窗视觉阶段区分「识别」与「修改/润色」，
    /// 不改变 `recorderStatus` 的录音状态机契约（保证 Fn 松开仍正常停止录音）。
    @Published public private(set) var isStreamingRefining: Bool = false
    /// 归一化音频电平（0…1），驱动灵动岛波形；非录音时为 nil。
    @Published public var audioLevel: Float = 0

    /// 供波形使用的归一化电平：仅 listening 时有值，其余状态返回 nil（波形转不定态/静止）。
    public var normalizedAudioLevel: Double? {
        recorderStatus == .listening ? Double(max(0, min(1, audioLevel))) : nil
    }

    /// 浮窗视觉呈现阶段：录音状态机保持 `recorderStatus == .listening`，
    /// 当后台流式润色正在运行或已产出流式改写时向浮窗反馈 `.refining`，
    /// 使「识别（青蓝）」与「修改/润色（紫罗兰·暖金）」两阶段在视觉上可明确区分。
    public var visualStatus: RecorderStatus {
        if recorderStatus == .listening, isStreamingRefining {
            return .refining
        }
        return recorderStatus
    }

    /// 完成回调（参数为最终文本）
    public var onComplete: ((String) -> Void)?
    /// 无识别结果回调（如空转录）
    public var onNoResult: (() -> Void)?

    /// 当前 session 的识别阶段已结束；不携带用户文本。
    public var onRecognitionEnded: (() -> Void)?
    /// 浮窗可以安全隐藏的视觉边界：
    /// - 自动精炼开启且进入 `.refining` 时：在粘贴完成（`copyWithChangeCount` + `pasteOutput` 返回）瞬间触发，
    ///   让暖紫金流光精炼态与实时润色文本持续可见直至文本落地，消除“panel 消失后干等”空窗；
    /// - 自动精炼关闭、空识别、取消或出错时：在识别结束或中止边界立即触发。
    public var onReadyToDismissPanel: (() -> Void)?

    // MARK: - 内部状态

    public private(set) var rawTranscription: String = ""
    private var isProcessing: Bool = false
    private var isStartingRecordingInternal: Bool = false
    private var shouldStopAfterStart: Bool = false
    private var releaseSnapshot: QuickRecordingReleaseSnapshot?
    private var isDiscardingRelease = false
    private var finalResultCapture: QuickRecordingFinalResultWaiter?
    private var releasePreparationError: Error?
    private var recognitionEnded = false
    private var panelDismissed = false
    private var releaseDeadlineJob: (any QuickRecordingDeadlineJob)?
    private final class RevokedGenerationSet: Sendable {
        private let lock = Mutex<Set<UInt64>>([])
        func insert(_ generation: UInt64) { _ = lock.withLock { $0.insert(generation) } }
        func contains(_ generation: UInt64) -> Bool { lock.withLock { $0.contains(generation) } }
    }
    private var releaseOutputRevokedByCancellation = false
    private let revokedGenerations = RevokedGenerationSet()

    private func isGenerationRevoked(_ generation: UInt64) -> Bool {
        releaseOutputRevokedByCancellation || revokedGenerations.contains(generation)
    }
    private var releaseCompletionTask: Task<Void, Error>?
    private var sessionGeneration: UInt64 = 0
    private var muteSessionID = UUID()
    private var restoredMuteSessionID: UUID?
    private var releaseDeadlineExpired = false
    private var hasCompletedOutput = false
    private var hasDeliveredOutput = false
    private var pendingOutput: String?
    private var pasteAllowed = false
    private var activeOperations = 0
    private var resourceWaiters: [CheckedContinuation<Void, Never>] = []

    public var hasPendingReleaseResources: Bool { activeOperations != 0 }

    /// 终态可以先保存；资源持有者退出前，App 不得释放录音占用。
    public func waitForReleaseResources() async {
        guard hasPendingReleaseResources else { return }
        await withCheckedContinuation { resourceWaiters.append($0) }
    }

    private func endOperation() {
        activeOperations -= 1
        guard activeOperations == 0 else { return }
        let waiters = resourceWaiters
        resourceWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    public var isStartingRecording: Bool {
        isStartingRecordingInternal
    }

    deinit {
        Task { [muteGuard, muteSessionID] in
            await muteGuard?.restore(sessionID: muteSessionID)
        }
        releaseDeadlineJob?.cancel()
        releaseCompletionTask?.cancel()
    }

    public var showsLiveTranscription: Bool {
        guard !liveTranscription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }

        switch recorderStatus {
        case .listening, .transcribing, .refining:
            return true
        case .idle, .done, .error:
            return false
        }
    }

    /// 录音时展示原文；一旦流式润色产出改写或进入润色/完成阶段，展示已润色文本，空结果不清空原文；错误且无原文时展示错误消息。
    public var displayedTranscription: String {
        switch recorderStatus {
        case .idle: return ""
        case .error:
            return liveTranscription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (errorMessage ?? "")
                : liveTranscription
        case .listening:
            if isStreamingRefining, !refinedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return refinedText
            }
            return liveTranscription
        case .refining, .done:
            return refinedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? liveTranscription : refinedText
        default: return liveTranscription
        }
    }

    public func elapsedRecordingTime(at date: Date) -> TimeInterval {
        guard let sessionStartTime else { return 0 }
        return max(0, (recordingStopTime ?? date).timeIntervalSince(sessionStartTime))
    }

    public func setPressTimeApplication(_ application: FocusedApplicationIdentity?, context: FocusedContextSnapshot? = nil) {
        frontmostApplication = application
        pressTimeContext = context?.application == application ? context : nil
    }

    public func copyRecognizedText() {
        guard !isDiscardingRelease, !liveTranscription.isEmpty else { return }
        clipboardService.copy(liveTranscription)
    }

    public func cancelFromPanel() async {
        guard recorderStatus == .listening || recorderStatus == .error, !isStartingRecordingInternal else { return }
        await cancelRecording()
        onNoResult?()
    }

    // MARK: - Init

    public init(
        recordingUseCase: RecordingUseCase,
        transcriptionUseCase: TranscriptionUseCase,
        refinementUseCase: RefinementUseCase,
        clipboardService: ClipboardService,
        streamingCoordinator: (any StreamingInputCoordinator)? = nil,
        autoRefinementGate: AutoRefinementGate = AutoRefinementGate(enabled: true),
        logger: Logger? = nil,
        telemetryService: (any TelemetryService)? = nil,
        accessibilityService: (any AccessibilityService)? = nil,
        dictionaryUseCase: (any VoiceDictionaryUseCase)? = nil,
        postPasteObservation: (any PostPasteEditObservationUseCase)? = nil,
        muteGuard: (any SystemAudioMuteGuarding)? = nil,
        cueCompletion: any QuickRecordingCueCompleting = NoopQuickRecordingCueCompletion(),
        frontmostApplication: FocusedApplicationIdentity? = nil,
        deadlineScheduler: any QuickRecordingDeadlineScheduling = ContinuousQuickRecordingDeadlineScheduler(),
        releaseTimeout: Duration = QuickRecordingReleaseLifecycle.recognitionTimeout,
        timingStore: PipelineTimingStore? = nil,
        providerLabelsProvider: (@MainActor @Sendable () -> (asr: String?, llm: String?))? = nil
    ) {
        self.recordingUseCase = recordingUseCase
        self.transcriptionUseCase = transcriptionUseCase
        self.refinementUseCase = refinementUseCase
        self.clipboardService = clipboardService
        self.streamingCoordinator = streamingCoordinator
        self.autoRefinementGate = autoRefinementGate
        self.logger = logger ?? PrintLogger(subsystem: "QuickRecordingVM")
        self.telemetryService = telemetryService
        self.accessibilityService = accessibilityService
        self.dictionaryUseCase = dictionaryUseCase
        self.postPasteObservation = postPasteObservation
        self.muteGuard = muteGuard
        self.cueCompletion = cueCompletion
        self.deadlineScheduler = deadlineScheduler
        self.releaseTimeout = releaseTimeout
        self.timingStore = timingStore
        self.providerLabelsProvider = providerLabelsProvider
        self.frontmostApplication = frontmostApplication
        self.requiresFocusedApplicationValidation = accessibilityService != nil

        bindUseCases()
    }

    // MARK: - 绑定 UseCase 发布者

    private func bindUseCases() {
        recordingUseCase.statePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, !self.hasCompletedOutput else { return }
                if state.isActive {
                    self.recorderStatus = .listening
                } else if !self.isProcessing {
                    self.recorderStatus = .idle
                }
            }
            .store(in: &cancellables)

        // 音频电平 → 波形
        recordingUseCase.audioLevelPublisher
            .receive(on: DispatchQueue.main)
            .assign(to: &$audioLevel)

        transcriptionUseCase.liveTextPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] text in
                guard let self, !self.isDiscardingRelease, !self.hasCompletedOutput else { return }
                // 收尾时识别服务可能先清空临时流；已显示文字要保留到最终结果到达。
                if self.isProcessing && text.isEmpty { return }
                if !self.isProcessing && text != self.liveTranscription {
                    // 新的实时语音识别文本到来，视觉切回「识别」阶段；等本轮润色触发再切入「修改/润色」色板。
                    self.isStreamingRefining = false
                }
                self.liveTranscription = text
            }
            .store(in: &cancellables)

        refinementUseCase.statePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, !self.isDiscardingRelease, !self.hasCompletedOutput else { return }
                if state.isRefining {
                    guard self.autoRefinementGate.isEnabled else { return }
                    if self.isProcessing {
                        self.recorderStatus = .refining
                    } else if self.recorderStatus == .listening {
                        self.isStreamingRefining = true
                    }
                } else if !self.isProcessing, case .error = state {
                    self.isStreamingRefining = false
                }
            }
            .store(in: &cancellables)

        // 流式协调器：订阅已精炼的语音文本用于实时显示
        if let coordinator = streamingCoordinator {
            coordinator.refinedVoiceTextPublisher
                .sink { [weak self] text in
                    guard let self, !self.isDiscardingRelease, !self.hasCompletedOutput else { return }
                    // send() 从 MainActor 发出，直接更新 refinedText
                    self.refinedText = text
                    if !text.isEmpty, self.autoRefinementGate.isEnabled {
                        if self.isProcessing {
                            self.recorderStatus = .refining
                        } else if self.recorderStatus == .listening {
                            self.isStreamingRefining = true
                        }
                    }
                }
                .store(in: &cancellables)
        }
    }

    // MARK: - 录音操作

    public func startRecording() async {
        guard activeOperations == 0 else { return }
        // 允许从 .error 状态重试
        if recorderStatus == .error {
            recorderStatus = .idle
            errorMessage = nil
        }
        guard recorderStatus == .idle, !isStartingRecordingInternal else {
            logger.debug("Start recording ignored because recorder is busy")
            return
        }
        activeOperations += 1
        defer { endOperation() }
        isStartingRecordingInternal = true
        sessionGeneration &+= 1
        let sessionID = UUID()
        muteSessionID = sessionID
        restoredMuteSessionID = nil
        cancelReleaseDeadline()
        releaseDeadlineExpired = false
        hasCompletedOutput = false
        hasDeliveredOutput = false
        releaseOutputRevokedByCancellation = false
        pendingOutput = nil
        cancelReleaseCompletionTask()
        shouldStopAfterStart = false
        releaseSnapshot = nil
        releasePreparationError = nil
        recognitionEnded = false
        panelDismissed = false
        cancelFinalResultCapture()
        isDiscardingRelease = false

        resetRecordingState()

        do {
            try await startPreparedRecording(sessionID: sessionID)
            isStartingRecordingInternal = false

            if shouldStopAfterStart {
                shouldStopAfterStart = false
                if isDiscardingRelease && hasCompletedOutput {
                    await cleanupFailedStart(sessionID: sessionID)
                } else {
                    await stopRecording()
                }
            }
        } catch {
            notifyRecognitionEnded()
            notifyReadyToDismissPanel()
            await cleanupFailedStart(sessionID: sessionID)
            isStartingRecordingInternal = false
            shouldStopAfterStart = false
            if hasCompletedOutput { return }
            if isDiscardingRelease && releasePreparationError == nil {
                recorderStatus = .idle
                onNoResult?()
            } else {
                errorMessage = "无法开始录音，请重试。"
                recorderStatus = .error
                logger.warning("recording_start_failed")
            }
        }
    }

    private func startPreparedRecording(sessionID: UUID) async throws {
        guard let control = recordingUseCase as? any QuickRecordingUseCase else {
            throw VoxError.transcriptionFailed(reason: "Quick recording release control unavailable")
        }
        try control.prepareQuickRecording()
        finalResultCapture = QuickRecordingFinalResultWaiter(
            publisher: transcriptionUseCase.finalResultPublisher, armImmediately: false
        )
        await cueCompletion.waitForCompletion()
        guard !Task.isCancelled, !isDiscardingRelease else { throw CancellationError() }
        await muteGuard?.muteAfterCueCompletion(sessionID: sessionID)
        guard !Task.isCancelled, !isDiscardingRelease else { throw CancellationError() }
        try await recordingUseCase.startRecording()
        if !hasCompletedOutput { recorderStatus = .listening }
        sessionStartTime = Date()
        logger.debug("Recording started")
        if let coordinator = streamingCoordinator, !isDiscardingRelease, !hasCompletedOutput {
            await coordinator.startStreaming()
            if isDiscardingRelease || hasCompletedOutput { coordinator.cancel() }
        }
    }

    private func cleanupFailedStart(sessionID: UUID) async {
        await muteGuard?.restore(sessionID: sessionID)
        cancelPendingProcessing()
        if releasePreparationError == nil, let control = recordingUseCase as? any QuickRecordingUseCase,
           let snapshot = releaseSnapshot ?? (try? control.freezeQuickRecordingRelease()) {
            let discard = QuickRecordingReleaseSnapshot(sessionID: snapshot.sessionID, hasRecognizedSpeech: false)
            try? await control.completeQuickRecordingRelease(discard)
        } else {
            await abortUnverifiedRelease()
        }
        await streamingCoordinator?.waitForCleanup()
    }

    private func abortUnverifiedRelease() async {
        isDiscardingRelease = true
        if let control = recordingUseCase as? any QuickRecordingUseCase {
            await control.abortUnverifiedQuickRecordingRelease()
        }
    }

    private func resetRecordingState() {
        liveTranscription = ""
        refinedText = ""
        rawTranscription = ""
        errorMessage = nil
        isProcessing = false
        isStreamingRefining = false
        sessionStartTime = nil
        recordingStopTime = nil
        recordingStopInstant = nil
        transcriptionEndTime = nil
        currentSessionAsrDurationMs = nil
        currentSessionRefinementDurationMs = nil
        hasRecordedTimingForSession = false
        transcriptionUseCase.clearLiveText()
    }

    /// 同步冻结一次 Apple 资格；供 Fn handler 在任何 await 或任务调度前调用。
    @discardableResult
    public func prepareQuickRecordingRelease(at releasedAt: ContinuousClock.Instant = .now) -> Bool {
        if let releaseSnapshot { return releaseSnapshot.hasRecognizedSpeech }
        guard releasePreparationError == nil,
              isStartingRecordingInternal || recorderStatus == .listening, !isProcessing else { return false }
        do {
            guard let control = recordingUseCase as? any QuickRecordingUseCase else {
                throw VoxError.transcriptionFailed(reason: "Quick recording release control unavailable")
            }
            let snapshot = try control.freezeQuickRecordingRelease()
            releaseSnapshot = snapshot
            if snapshot.hasRecognizedSpeech {
                scheduleReleaseDeadline(at: releasedAt.advanced(by: releaseTimeout), for: sessionGeneration)
            } else {
                isDiscardingRelease = true
                cancelPendingProcessing()
            }
            return snapshot.hasRecognizedSpeech
        } catch {
            releasePreparationError = error
            isDiscardingRelease = true
            cancelPendingProcessing()
            return false
        }
    }

    public func stopRecording() async {
        guard isStartingRecordingInternal || recorderStatus == .listening || releaseSnapshot != nil || releasePreparationError != nil,
              !isProcessing, recordingStopTime == nil else { return }
        prepareQuickRecordingRelease()
        if isStartingRecordingInternal {
            shouldStopAfterStart = true
            return
        }
        activeOperations += 1
        defer { endOperation() }
        let sessionID = muteSessionID
        isProcessing = true
        recordingStopTime = Date()
        recordingStopInstant = ContinuousClock.now
        do {
            if let releasePreparationError {
                await abortUnverifiedRelease()
                throw releasePreparationError
            }
            guard let snapshot = releaseSnapshot else { throw CancellationError() }
            if !hasCompletedOutput { recorderStatus = .transcribing }
            if snapshot.hasRecognizedSpeech {
                try await finishEligibleRecording(snapshot)
            } else {
                try await discardEmptyRecording(snapshot, sessionID: sessionID)
            }
        } catch {
            let cancelled = Task.isCancelled || releaseOutputRevokedByCancellation
            if !hasCompletedOutput || releaseOutputRevokedByCancellation {
                releaseOutputRevokedByCancellation = false
                if cancelled {
                    hasCompletedOutput = true
                    pasteAllowed = false
                    pendingOutput = nil
                }
                notifyRecognitionEnded()
                notifyReadyToDismissPanel()
                cancelPendingProcessing()
                await restoreMuteOnce(sessionID: sessionID)
                if cancelled {
                    recorderStatus = .idle
                } else {
                    errorMessage = "录音处理失败，请重试。"
                    recorderStatus = .error
                }
                isProcessing = false
            }
        }
        await streamingCoordinator?.waitForCleanup()
    }

    private func discardEmptyRecording(_ snapshot: QuickRecordingReleaseSnapshot, sessionID: UUID) async throws {
        guard let control = recordingUseCase as? any QuickRecordingUseCase else { return }
        try await control.completeQuickRecordingRelease(snapshot)
        await restoreMuteOnce(sessionID: sessionID)
        recorderStatus = .idle
        isProcessing = false
        notifyReadyToDismissPanel()
        logger.debug("Quick recording discarded without Apple speech")
        onNoResult?()
    }

    private func finishEligibleRecording(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        let generation = sessionGeneration
        guard let control = recordingUseCase as? any QuickRecordingUseCase else { return }
        let liveSnapshot = liveTranscription
        let finalResult = finalResultCapture
        defer { cancelFinalResultCapture() }
        let sessionID = muteSessionID
        try await withTaskCancellationHandler {
            do {
                try await completeQuickRecordingRelease(snapshot, using: control)
                await restoreMuteOnce(sessionID: sessionID)
            } catch {
                await restoreMuteOnce(sessionID: sessionID)
                if releaseOutputRevokedByCancellation || Task.isCancelled { throw error }
                if releaseDeadlineExpired || hasCompletedOutput { return }
                throw error
            }
            try Task.checkCancellation()
            guard generation == sessionGeneration, !hasCompletedOutput, !releaseDeadlineExpired,
                  !isGenerationRevoked(sessionGeneration), let finalResult else { return }
            let captured = finalResult.capturedText ?? ""
            let raw = captured.isEmpty
                ? await waitForCompletedTranscription(finalResultTask: finalResult.task, liveSnapshot: liveSnapshot)
                : captured
            try Task.checkCancellation()
            guard !hasCompletedOutput, !releaseDeadlineExpired, !isGenerationRevoked(sessionGeneration),
                  generation == sessionGeneration else { return }
            rawTranscription = raw
            notifyRecognitionEnded()
            recordTranscriptionCompletion()
            guard !rawTranscription.isEmpty else {
                await finishWithoutResult(generation: generation)
                return
            }
            if autoRefinementGate.isEnabled {
                recorderStatus = .refining
            } else {
                // 未开启自动精炼时不进入暖色精炼态，识别结束即收起浮窗。
                notifyReadyToDismissPanel()
            }
            if let coordinator = streamingCoordinator {
                let stopStreamStart = ContinuousClock.now
                await coordinator.stopStreaming()
                try Task.checkCancellation()
                guard generation == sessionGeneration, !releaseDeadlineExpired,
                      !isGenerationRevoked(sessionGeneration) else { return }
                if autoRefinementGate.isEnabled {
                    if let coordinatorMs = coordinator.lastRefinementDurationMs {
                        currentSessionRefinementDurationMs = coordinatorMs
                    } else if !refinedText.isEmpty, refinedText != rawTranscription {
                        currentSessionRefinementDurationMs = Self.durationMilliseconds(stopStreamStart.duration(to: .now))
                    } else {
                        currentSessionRefinementDurationMs = nil
                    }
                } else {
                    currentSessionRefinementDurationMs = nil
                }
                await completeWithText(ensureSentenceTerminator(refinedText.isEmpty ? rawTranscription : refinedText), generation: generation)
            } else {
                try await transcriptionUseCase.commitCurrentTranscription()
                try Task.checkCancellation()
                guard generation == sessionGeneration, !hasCompletedOutput, !releaseDeadlineExpired,
                      !isGenerationRevoked(sessionGeneration) else { return }
                if !autoRefinementGate.isEnabled {
                    currentSessionRefinementDurationMs = nil
                    let locallyCorrected = await dictionaryUseCase?.applyLocally(to: rawTranscription) ?? rawTranscription
                    guard !Task.isCancelled, generation == sessionGeneration, !hasCompletedOutput,
                          !releaseDeadlineExpired, !isGenerationRevoked(sessionGeneration) else { return }
                    await completeWithText(ensureSentenceTerminator(locallyCorrected), generation: generation)
                } else {
                    performRefinement(generation: generation)
                }
            }
        } onCancel: { [revokedGenerations] in
            revokedGenerations.insert(generation)
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == generation, !self.hasDeliveredOutput else { return }
                self.releaseOutputRevokedByCancellation = true
                self.hasCompletedOutput = true
                self.pasteAllowed = false
                self.pendingOutput = nil
                self.cancelReleaseDeadline()
                self.cancelReleaseCompletionTask()
                self.streamingCoordinator?.cancel()
            }
        }
    }

    private func recordTranscriptionCompletion() {
        let now = Date()
        transcriptionEndTime = now
        if let stopInstant = recordingStopInstant {
            currentSessionAsrDurationMs = Self.durationMilliseconds(stopInstant.duration(to: .now))
        } else if let stopTime = recordingStopTime {
            currentSessionAsrDurationMs = max(0, Int((now.timeIntervalSince(stopTime) * 1000).rounded()))
        }
        liveTranscription = rawTranscription
        logger.log(.debug, "Recording stopped", context: ["transcription_length": rawTranscription.count])
        if let start = sessionStartTime {
            telemetryService?.track(name: VoxPocketTelemetryEventName.transcriptionCompleted.rawValue,
                                   properties: ["duration_ms": String(Int(now.timeIntervalSince(start) * 1000)),
                                                "char_count": String(rawTranscription.count), "source": "quick"])
        }
    }

    private func cancelFinalResultCapture() {
        finalResultCapture?.cancel()
        finalResultCapture = nil
    }

    private func notifyRecognitionEnded() {
        cancelFinalResultCapture()
        guard !recognitionEnded else { return }
        recognitionEnded = true
        onRecognitionEnded?()
    }

    private func notifyReadyToDismissPanel() {
        guard !panelDismissed else { return }
        panelDismissed = true
        onReadyToDismissPanel?()
    }

    private func cancelPendingProcessing() {
        cancelReleaseDeadline()
        cancelReleaseCompletionTask()
        cancelFinalResultCapture()
        streamingTask?.cancel()
        streamingCoordinator?.cancel()
        refinementUseCase.cancel()
    }

    public func cancelRecording() async {
        let needsDiscard = recorderStatus == .listening && recordingStopTime == nil && !isStartingRecordingInternal
        if isStartingRecordingInternal { shouldStopAfterStart = true }
        activeOperations += 1
        defer { endOperation() }
        isDiscardingRelease = true
        hasCompletedOutput = true
        pendingOutput = nil
        pasteAllowed = false
        cancelPendingProcessing()
        notifyRecognitionEnded()
        notifyReadyToDismissPanel()
        let sessionID = muteSessionID

        if needsDiscard, let control = recordingUseCase as? any QuickRecordingUseCase {
            if let snapshot = releaseSnapshot ?? (try? control.freezeQuickRecordingRelease()) {
                let discard = QuickRecordingReleaseSnapshot(sessionID: snapshot.sessionID, hasRecognizedSpeech: false)
                try? await control.completeQuickRecordingRelease(discard)
            } else {
                await abortUnverifiedRelease()
            }
        }
        await restoreMuteOnce(sessionID: sessionID)
        await streamingCoordinator?.waitForCleanup()
        recorderStatus = .idle
        isProcessing = false
        isStreamingRefining = false
        logger.debug("Recording cancelled")
    }

    // MARK: - LLM 优化 → 复制粘贴 → 完成

    /// 停止录音后，等待识别流的最终结果收敛，避免松手瞬间丢字。
    ///
    /// 优先等待 finalResultPublisher（包含 WhisperKit + LLM 合并结果），
    /// 超时后回退到轮询 liveTranscription 收敛；若 liveTranscription 被 Apple Speech
    /// 错误清空，则使用 liveSnapshot 兜底，避免丢弃已识别内容。
    private func waitForCompletedTranscription(
        finalResultTask: Task<String?, Never>,
        liveSnapshot: String = "",
        settleMaxWait: TimeInterval = 0.8
    ) async -> String {
        let finalText = await withTaskCancellationHandler {
            await finalResultTask.value
        } onCancel: { finalResultTask.cancel() }
        if let finalText {
            logger.debug("waitForCompletedTranscription: got finalResult (length=\(finalText.count))")
            return finalText
        }

        if releaseDeadlineExpired {
            let captured = finalResultCapture?.capturedText ?? ""
            if !captured.isEmpty { return captured }
            return liveTranscription.isEmpty ? liveSnapshot : liveTranscription
        }

        logger.debug("waitForCompletedTranscription: finalResultTask timed out, falling back to settle (liveTranscription length=\(self.liveTranscription.count))")
        let settled = await waitForTranscriptionToSettle(maxWait: settleMaxWait)
        if !settled.isEmpty { return settled }
        if !liveSnapshot.isEmpty {
            logger.debug("waitForCompletedTranscription: settled empty, using liveSnapshot (length=\(liveSnapshot.count))")
        }
        return liveSnapshot
    }

    private func waitForTranscriptionToSettle(
        maxWait: TimeInterval = 0.8,
        quietWindow: TimeInterval = 0.12,
        pollInterval: TimeInterval = 0.03
    ) async -> String {
        var lastSnapshot = liveTranscription
        var lastChange = Date()
        let deadline = Date().addingTimeInterval(maxWait)

        while Date() < deadline {
            guard !Task.isCancelled else { return "" }
            if releaseDeadlineExpired { return liveTranscription.isEmpty ? lastSnapshot : liveTranscription }
            try? await Task.sleep(for: .seconds(pollInterval))
            if releaseDeadlineExpired { return liveTranscription.isEmpty ? lastSnapshot : liveTranscription }

            if liveTranscription != lastSnapshot {
                lastSnapshot = liveTranscription
                lastChange = Date()
                continue
            }

            if Date().timeIntervalSince(lastChange) >= quietWindow {
                break
            }
        }

        return liveTranscription
    }

    private func performRefinement(generation: UInt64) {
        let refinementStart = ContinuousClock.now
        let metadata = TranscriptionMetadata(
            type: .final,
            confidence: nil,
            locale: transcriptionUseCase.currentLanguage
        )
        let stream = refinementUseCase.refineStreaming(
            customPrompt: nil,
            transcriptionMetadata: metadata
        )

        activeOperations += 1
        streamingTask = Task {
            defer { self.streamingTask = nil; self.endOperation() }
            var finalChunk = ""
            do {
                for try await event in stream {
                    guard !Task.isCancelled, !self.hasCompletedOutput else { return }
                    switch event {
                    case .chunk(let text):
                        finalChunk = text
                        self.refinedText = text
                    case .state:
                        break
                    }
                }

                if !Task.isCancelled {
                    guard self.sessionGeneration == generation else { return }
                    let refinementMs = Self.durationMilliseconds(refinementStart.duration(to: .now))
                    var reconciler = StreamingTextReconciler()
                    let currentRefinedText = reconciler.finalize(
                        snapshot: self.rawTranscription,
                        refined: finalChunk
                    )
                    self.refinedText = currentRefinedText
                    let locallyCorrected = await self.dictionaryUseCase?.applyLocally(to: currentRefinedText) ?? currentRefinedText
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    let outputText = self.ensureSentenceTerminator(locallyCorrected)
                    self.currentSessionRefinementDurationMs = refinementMs
                    self.logger.log(.debug, "Refinement completed", context: [
                        "raw_length": self.rawTranscription.count,
                        "refined_length": self.refinedText.count,
                        "output_length": outputText.count,
                        "text_changed": outputText != self.rawTranscription
                    ])
                    self.telemetryService?.track(
                        name: VoxPocketTelemetryEventName.refinementCompleted.rawValue,
                        properties: [
                            "duration_ms": String(refinementMs),
                            "raw_length": String(self.rawTranscription.count),
                            "refined_length": String(outputText.count),
                            "source": "quick"
                        ]
                    )
                    await self.completeWithText(outputText, generation: generation)
                }
            } catch {
                guard !Task.isCancelled, !self.hasCompletedOutput, self.sessionGeneration == generation else { return }
                // 优化失败，使用本地词典修正后的原始转录
                self.currentSessionRefinementDurationMs = nil
                let locallyCorrectedRaw = await self.dictionaryUseCase?.applyLocally(to: self.rawTranscription) ?? self.rawTranscription
                let outputText = self.ensureSentenceTerminator(locallyCorrectedRaw)
                self.logger.log(.debug, "Refinement failed, fallback to raw transcription", context: [
                    "raw_length": self.rawTranscription.count,
                    "output_length": outputText.count,
                    "text_changed": outputText != self.rawTranscription
                ])
                await self.completeWithText(outputText, generation: generation)
            }
        }
    }

    private static let sentenceTerminators = CharacterSet(charactersIn: ".!?。！？")
    private static let trailingClosers = CharacterSet(charactersIn: "\"'”’）)]】》」』")

    /// 确保输出文本有句末终止标点，避免模型偶发返回无标点结果。
    private func ensureSentenceTerminator(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard !Self.endsWithSentenceTerminator(trimmed) else { return trimmed }

        let code = transcriptionUseCase.currentLanguage.language.languageCode?.identifier ?? ""
        let terminator = code.hasPrefix("zh") ? "。" : "."
        return trimmed + terminator
    }

    private static func endsWithSentenceTerminator(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard !scalars.isEmpty else { return false }

        var index = scalars.count - 1
        while trailingClosers.contains(scalars[index]), index > 0 {
            index -= 1
        }
        return sentenceTerminators.contains(scalars[index])
    }

    // DEBUG: 追踪 completeWithText 调用次数，排查双次粘贴问题
    private var completeCallCount = 0

    /// 复制到剪贴板、模拟粘贴、触发完成回调
    private func completeWithText(_ text: String, generation: UInt64) async {
        guard !isDiscardingRelease, generation == sessionGeneration, !hasCompletedOutput else { return }
        guard !text.isEmpty else {
            await finishWithoutResult(generation: generation)
            return
        }
        guard generation == sessionGeneration, !hasCompletedOutput, !isGenerationRevoked(sessionGeneration), !Task.isCancelled else { return }
        hasCompletedOutput = true
        pendingOutput = text
        completeCallCount += 1
        logger.log(.debug, "completeWithText called", context: [
            "call_count": completeCallCount,
            "text_length": text.count
        ])

        let sessionID = muteSessionID
        if releaseCompletionTask == nil {
            await restoreMuteOnce(sessionID: sessionID)
        }
        guard !isDiscardingRelease, !isGenerationRevoked(sessionGeneration), !Task.isCancelled,
              generation == sessionGeneration, pendingOutput != nil else {
            pasteAllowed = false
            pendingOutput = nil
            if !hasDeliveredOutput, generation == sessionGeneration {
                cancelReleaseDeadline()
                isProcessing = false
                recorderStatus = .idle
                onNoResult?()
            }
            return
        }
        // 热路径：复制并粘贴（Cmd+V）绝对优先于会触发 MenuBarExtra / Swift Charts / 浮窗重绘的 @Published 更新，
        // 消除 LLM 结束 → Cmd+V 之间 80–160ms 的主线程渲染尾延迟。
        let copyReceipt = clipboardService.copyWithChangeCount(text)
        pasteAllowed = copyReceipt.succeeded
        let expectedChangeCount = copyReceipt.changeCount
        // 超时降级先交付保存；AX 或合成粘贴挂起时只保留资源占用。
        if releaseDeadlineExpired {
            publishCompletedState(text)
            deliverPendingOutput()
        }
        if pasteAllowed { await pasteOutput(text, expectedChangeCount: expectedChangeCount) }
        pasteAllowed = false
        // 粘贴发完 Cmd+V 瞬间立即收起刘海浮窗（不占粘贴前热路径，且让文字落地与浮窗收起同步）。
        notifyReadyToDismissPanel()
        guard !isDiscardingRelease, !isGenerationRevoked(sessionGeneration), !Task.isCancelled,
              generation == sessionGeneration else {
            deliverPendingOutput()
            return
        }
        publishCompletedState(text)
        deliverPendingOutput()
    }

    /// 粘贴落位后再发布终态 UI 状态与管道耗时，避免阻塞 Cmd+V 热路径。
    private func publishCompletedState(_ text: String) {
        if refinedText != text {
            refinedText = text
        }
        if recorderStatus != .done {
            recorderStatus = .done
        }
        recordPipelineTimingOnce()
    }

    private func deliverPendingOutput() {
        guard !isDiscardingRelease, !isGenerationRevoked(sessionGeneration), !Task.isCancelled, let text = pendingOutput else {
            pendingOutput = nil
            if !hasDeliveredOutput {
                cancelReleaseDeadline()
                isProcessing = false
                recorderStatus = .idle
                onNoResult?()
            }
            return
        }
        pendingOutput = nil
        hasDeliveredOutput = true
        cancelReleaseDeadline()
        isProcessing = false
        onComplete?(text)
    }

    private func pasteOutput(_ text: String, expectedChangeCount: Int?) async {
        let observationTarget = pressTimeContext
        if requiresFocusedApplicationValidation {
            guard pasteAllowed,
                  !isDiscardingRelease,
                  !isGenerationRevoked(sessionGeneration),
                  !Task.isCancelled,
                  let frontmostApplication,
                  accessibilityService?.focusedApplicationIdentity() == frontmostApplication else {
                return
            }
            if let target = observationTarget, target.application != frontmostApplication {
                return
            }
        } else {
            guard pasteAllowed, !isDiscardingRelease, !isGenerationRevoked(sessionGeneration), !Task.isCancelled else { return }
        }
        do {
            let didPostPaste = try await clipboardService.simulatePaste(
                expectedChangeCount: expectedChangeCount,
                beforePost: { @MainActor [weak self] in
                    guard let self, self.pasteAllowed, !self.isDiscardingRelease, !self.isGenerationRevoked(self.sessionGeneration) else { return false }
                    guard self.requiresFocusedApplicationValidation else { return true }
                    guard self.frontmostApplication != nil,
                          self.accessibilityService?.focusedApplicationIdentity() == self.frontmostApplication else {
                        return false
                    }
                    // When press-time AX text snapshot was captured (standard AppKit text fields),
                    // verify the focused element and selection did not change before posting Cmd+V.
                    // When pressTimeContext is nil (terminals, Electron/web inputs, or before AX permission
                    // is granted), allow paste as long as the frontmost app PID did not switch and the
                    // current focused element is not a secure/password input.
                    if let target = observationTarget {
                        guard let currentContext = await self.accessibilityService?.focusedContextSnapshot(),
                              currentContext == target,
                              self.pasteAllowed,
                              !self.isDiscardingRelease,
                              !self.isGenerationRevoked(self.sessionGeneration),
                              self.accessibilityService?.focusedApplicationIdentity() == self.frontmostApplication else {
                            return false
                        }
                    } else if await self.accessibilityService?.isFocusedElementSecureInput() == true {
                        return false
                    }
                    guard self.pasteAllowed,
                          !self.isDiscardingRelease,
                          !self.isGenerationRevoked(self.sessionGeneration),
                          self.accessibilityService?.focusedApplicationIdentity() == self.frontmostApplication else {
                        return false
                    }
                    return true
                },
                finalCheck: { @MainActor [weak self] in
                    guard let self, self.pasteAllowed, !self.isDiscardingRelease, !self.isGenerationRevoked(self.sessionGeneration) else { return false }
                    guard self.requiresFocusedApplicationValidation else { return true }
                    return self.frontmostApplication != nil
                        && self.accessibilityService?.focusedApplicationIdentity() == self.frontmostApplication
                }
            )
            guard !Task.isCancelled, !isDiscardingRelease, !isGenerationRevoked(sessionGeneration), pasteAllowed else { return }
            if didPostPaste, let observationTarget {
                postPasteObservation?.start(pastedText: text, replacing: observationTarget)
            }
            logger.log(.debug, "Pasted refined text", context: [
                "text_length": text.count,
                "text_changed_from_raw": text != rawTranscription,
                "posted_paste": didPostPaste
            ])
        } catch {
            logger.log(.debug, "Paste simulation failed", context: [
                "error": "paste_failed"
            ])
        }

    }

    private func scheduleReleaseDeadline(at deadline: ContinuousClock.Instant, for generation: UInt64) {
        releaseDeadlineJob = deadlineScheduler.schedule(at: deadline) { [weak self] in
            Task { @MainActor [weak self] in
                await self?.releaseDeadlineReached(generation: generation)
            }
        }
    }

    private func cancelReleaseDeadline() {
        releaseDeadlineJob?.cancel()
        releaseDeadlineJob = nil
    }

    private func releaseDeadlineReached(generation: UInt64) async {
        guard generation == sessionGeneration, releaseDeadlineJob != nil, !releaseDeadlineExpired,
              !isGenerationRevoked(generation) else { return }
        guard releaseCompletionTask?.isCancelled != true else { return }
        releaseDeadlineExpired = true
        if hasCompletedOutput {
            pasteAllowed = false
            if let text = pendingOutput {
                publishCompletedState(text)
            }
            deliverPendingOutput()
            return
        }
        activeOperations += 1
        defer { endOperation() }
        await finalizeWatchdogRaw(generation: generation)
    }

    /// Watchdog 的唯一原文终态出口。
    private func finalizeWatchdogRaw(generation: UInt64) async {
        let raw = [rawTranscription, finalResultCapture?.capturedText ?? "", liveTranscription]
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
        guard !raw.isEmpty else {
            await finishWithoutResult(generation: generation)
            return
        }
        cancelReleaseCompletionTask()
        finalResultCapture?.cancel()
        streamingTask?.cancel()
        streamingCoordinator?.cancel()
        refinementUseCase.cancel()
        rawTranscription = raw
        if !recognitionEnded {
            notifyRecognitionEnded()
            recordTranscriptionCompletion()
        }
        notifyReadyToDismissPanel()
        currentSessionRefinementDurationMs = nil
        // Watchdog 复用正常的 focus guard、copy/paste、保存和完成回调路径。
        await completeWithText(ensureSentenceTerminator(raw), generation: generation)
    }

    private func completeQuickRecordingRelease(
        _ snapshot: QuickRecordingReleaseSnapshot,
        using control: any QuickRecordingUseCase
    ) async throws {
        let task = Task { try await control.completeQuickRecordingRelease(snapshot) }
        releaseCompletionTask = task
        defer { releaseCompletionTask = nil }
        let generation = sessionGeneration
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: {
            task.cancel()
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == generation,
                      self.releaseCompletionTask != nil, !self.hasDeliveredOutput else { return }
                self.releaseOutputRevokedByCancellation = true
                self.hasCompletedOutput = true
                self.pasteAllowed = false
                self.pendingOutput = nil
                self.cancelReleaseDeadline()
            }
        }
    }

    private func cancelReleaseCompletionTask() {
        releaseCompletionTask?.cancel()
    }

    private func restoreMuteOnce(sessionID: UUID) async {
        guard restoredMuteSessionID != sessionID else { return }
        restoredMuteSessionID = sessionID
        await muteGuard?.restore(sessionID: sessionID)
    }

    private func finishWithoutResult(generation: UInt64) async {
        guard generation == sessionGeneration, !hasCompletedOutput else { return }
        hasCompletedOutput = true
        cancelPendingProcessing()
        let sessionID = muteSessionID
        notifyRecognitionEnded()
        notifyReadyToDismissPanel()
        await restoreMuteOnce(sessionID: sessionID)
        recorderStatus = .idle
        isProcessing = false
        onNoResult?()
    }

    private func recordPipelineTimingOnce() {
        guard !hasRecordedTimingForSession, let timingStore else { return }
        hasRecordedTimingForSession = true
        let labels = providerLabelsProvider?()
        let llmLabel = currentSessionRefinementDurationMs != nil
            ? (labels?.llm ?? refinementUseCase.providerDisplayName)
            : nil
        timingStore.record(PipelineTimingRecord(
            entryPoint: .quickRecording,
            asrDurationMs: currentSessionAsrDurationMs,
            refinementDurationMs: currentSessionRefinementDurationMs,
            asrProviderLabel: labels?.asr,
            llmProviderLabel: llmLabel
        ))
    }

    private static func durationMilliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let ms = Double(seconds) * 1000.0 + Double(attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }

}
#endif
