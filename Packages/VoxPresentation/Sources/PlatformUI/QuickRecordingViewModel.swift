import VoxRefine
import VoxKitBridge
#if os(macOS)
import Foundation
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
    private let logger: Logger
    private let telemetryService: (any TelemetryService)?
    private let accessibilityService: (any AccessibilityService)?
    private let dictionaryUseCase: (any VoiceDictionaryUseCase)?
    private let muteGuard: (any SystemAudioMuteGuarding)?
    private let cueCompletion: any QuickRecordingCueCompleting
    private let deadlineScheduler: any QuickRecordingDeadlineScheduling
    private let releaseTimeout: Duration
    private var frontmostApplication: FocusedApplicationIdentity?
    private let requiresFocusedApplicationValidation: Bool

    private var cancellables = Set<AnyCancellable>()
    private var streamingTask: Task<Void, Never>?
    private var postPasteObservationTask: Task<Void, Never>?

    // MARK: - 计时

    private var sessionStartTime: Date?
    private var recordingStopTime: Date?
    private var transcriptionEndTime: Date?

    // MARK: - Published 状态

    @Published public var recorderStatus: RecorderStatus = .idle
    @Published public var liveTranscription: String = ""
    @Published public var refinedText: String = ""
    @Published public var errorMessage: String?
    /// 归一化音频电平（0…1），驱动灵动岛波形；非录音时为 nil。
    @Published public var audioLevel: Float = 0

    /// 供波形使用的归一化电平：仅 listening 时有值，其余状态返回 nil（波形转不定态/静止）。
    public var normalizedAudioLevel: Double? {
        recorderStatus == .listening ? Double(max(0, min(1, audioLevel))) : nil
    }

    /// 完成回调（参数为最终文本）
    public var onComplete: ((String) -> Void)?
    /// 无识别结果回调（如空转录）
    public var onNoResult: (() -> Void)?

    /// 当前 session 的识别阶段已结束；不携带用户文本。
    public var onRecognitionEnded: (() -> Void)?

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
    private var releaseDeadlineJob: (any QuickRecordingDeadlineJob)?
    private var releaseCompletionTask: Task<Void, Error>?
    private var sessionGeneration: UInt64 = 0
    private var releaseDeadlineExpired = false
    private var hasCompletedOutput = false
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
        muteGuard?.restoreSynchronously()
        releaseDeadlineJob?.cancel()
        releaseCompletionTask?.cancel()
        postPasteObservationTask?.cancel()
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

    /// 录音时展示原文；润色中展示实际返回的更新，空结果不清空原文；错误且无原文时展示错误消息。
    public var displayedTranscription: String {
        switch recorderStatus {
        case .idle: return ""
        case .error:
            return liveTranscription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (errorMessage ?? "")
                : liveTranscription
        case .refining, .done:
            return refinedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? liveTranscription : refinedText
        default: return liveTranscription
        }
    }

    public func elapsedRecordingTime(at date: Date) -> TimeInterval {
        guard let sessionStartTime else { return 0 }
        return max(0, (recordingStopTime ?? date).timeIntervalSince(sessionStartTime))
    }

    public func setPressTimeApplication(_ application: FocusedApplicationIdentity?) {
        frontmostApplication = application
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
        logger: Logger? = nil,
        telemetryService: (any TelemetryService)? = nil,
        accessibilityService: (any AccessibilityService)? = nil,
        dictionaryUseCase: (any VoiceDictionaryUseCase)? = nil,
        muteGuard: (any SystemAudioMuteGuarding)? = nil,
        cueCompletion: any QuickRecordingCueCompleting = NoopQuickRecordingCueCompletion(),
        frontmostApplication: FocusedApplicationIdentity? = nil,
        deadlineScheduler: any QuickRecordingDeadlineScheduling = ContinuousQuickRecordingDeadlineScheduler(),
        releaseTimeout: Duration = QuickRecordingReleaseLifecycle.recognitionTimeout
    ) {
        self.recordingUseCase = recordingUseCase
        self.transcriptionUseCase = transcriptionUseCase
        self.refinementUseCase = refinementUseCase
        self.clipboardService = clipboardService
        self.streamingCoordinator = streamingCoordinator
        self.logger = logger ?? PrintLogger(subsystem: "QuickRecordingVM")
        self.telemetryService = telemetryService
        self.accessibilityService = accessibilityService
        self.dictionaryUseCase = dictionaryUseCase
        self.muteGuard = muteGuard
        self.cueCompletion = cueCompletion
        self.deadlineScheduler = deadlineScheduler
        self.releaseTimeout = releaseTimeout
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
                self.liveTranscription = text
            }
            .store(in: &cancellables)

        refinementUseCase.statePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                if state.isRefining && self.isProcessing {
                    self.recorderStatus = .refining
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
                    if !text.isEmpty && self.isProcessing {
                        self.recorderStatus = .refining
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
        cancelReleaseDeadline()
        releaseDeadlineExpired = false
        hasCompletedOutput = false
        pendingOutput = nil
        cancelReleaseCompletionTask()
        postPasteObservationTask?.cancel()
        postPasteObservationTask = nil
        shouldStopAfterStart = false
        releaseSnapshot = nil
        releasePreparationError = nil
        recognitionEnded = false
        cancelFinalResultCapture()
        isDiscardingRelease = false

        resetRecordingState()

        do {
            try await startPreparedRecording()
            isStartingRecordingInternal = false

            if shouldStopAfterStart {
                shouldStopAfterStart = false
                if isDiscardingRelease && hasCompletedOutput {
                    await cleanupFailedStart()
                } else {
                    await stopRecording()
                }
            }
        } catch {
            notifyRecognitionEnded()
            await cleanupFailedStart()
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

    private func startPreparedRecording() async throws {
        guard let control = recordingUseCase as? any QuickRecordingUseCase else {
            throw VoxError.transcriptionFailed(reason: "Quick recording release control unavailable")
        }
        try control.prepareQuickRecording()
        finalResultCapture = QuickRecordingFinalResultWaiter(
            publisher: transcriptionUseCase.finalResultPublisher, armImmediately: false
        )
        await cueCompletion.waitForCompletion()
        guard !Task.isCancelled, !isDiscardingRelease else {
            await muteGuard?.restore()
            throw CancellationError()
        }
        await muteGuard?.muteAfterCueCompletion()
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

    private func cleanupFailedStart() async {
        await muteGuard?.restore()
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
        sessionStartTime = nil
        recordingStopTime = nil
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
        isProcessing = true
        recordingStopTime = Date()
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
                try await discardEmptyRecording(snapshot)
            }
        } catch {
            if !hasCompletedOutput {
                notifyRecognitionEnded()
                cancelPendingProcessing()
                await muteGuard?.restore()
                errorMessage = "录音处理失败，请重试。"
                recorderStatus = .error
                isProcessing = false
            }
        }
        await streamingCoordinator?.waitForCleanup()
    }

    private func discardEmptyRecording(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        guard let control = recordingUseCase as? any QuickRecordingUseCase else { return }
        try await control.completeQuickRecordingRelease(snapshot)
        await muteGuard?.restore()
        recorderStatus = .idle
        isProcessing = false
        logger.debug("Quick recording discarded without Apple speech")
        onNoResult?()
    }

    private func finishEligibleRecording(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        let generation = sessionGeneration
        guard let control = recordingUseCase as? any QuickRecordingUseCase else { return }
        let liveSnapshot = liveTranscription
        let finalResult = finalResultCapture
        defer { cancelFinalResultCapture() }
        do {
            try await completeQuickRecordingRelease(snapshot, using: control)
        } catch {
            if releaseDeadlineExpired || hasCompletedOutput { return }
            throw error
        }
        guard generation == sessionGeneration, !hasCompletedOutput, !releaseDeadlineExpired,
              let finalResult else { return }
        await muteGuard?.restore()
        guard generation == sessionGeneration, !hasCompletedOutput else { return }
        try Task.checkCancellation()
        let captured = finalResult.capturedText ?? ""
        let raw = captured.isEmpty
            ? await waitForCompletedTranscription(finalResultTask: finalResult.task, liveSnapshot: liveSnapshot)
            : captured
        try Task.checkCancellation()
        guard !hasCompletedOutput, !releaseDeadlineExpired, generation == sessionGeneration else { return }
        rawTranscription = raw
        notifyRecognitionEnded()
        recordTranscriptionCompletion()
        guard !rawTranscription.isEmpty else {
            await finishWithoutResult(generation: generation)
            return
        }
        recorderStatus = .refining
        if let coordinator = streamingCoordinator {
            await coordinator.stopStreaming()
            guard generation == sessionGeneration, !releaseDeadlineExpired else { return }
            await completeWithText(ensureSentenceTerminator(refinedText.isEmpty ? rawTranscription : refinedText), generation: generation)
        } else {
            try await transcriptionUseCase.commitCurrentTranscription()
            guard generation == sessionGeneration, !hasCompletedOutput, !releaseDeadlineExpired else { return }
            performRefinement(generation: generation)
        }
    }

    private func recordTranscriptionCompletion() {
        let now = Date()
        transcriptionEndTime = now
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

    private func cancelPendingProcessing() {
        cancelReleaseDeadline()
        cancelReleaseCompletionTask()
        cancelFinalResultCapture()
        streamingTask?.cancel()
        streamingCoordinator?.cancel()
        refinementUseCase.cancel()
        postPasteObservationTask?.cancel()
        postPasteObservationTask = nil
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
        await muteGuard?.restore()

        if needsDiscard, let control = recordingUseCase as? any QuickRecordingUseCase {
            if let snapshot = releaseSnapshot ?? (try? control.freezeQuickRecordingRelease()) {
                let discard = QuickRecordingReleaseSnapshot(sessionID: snapshot.sessionID, hasRecognizedSpeech: false)
                try? await control.completeQuickRecordingRelease(discard)
            } else {
                await abortUnverifiedRelease()
            }
        }
        await streamingCoordinator?.waitForCleanup()
        recorderStatus = .idle
        isProcessing = false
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
        let refinementStart = Date()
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
                    var reconciler = StreamingTextReconciler()
                    let currentRefinedText = reconciler.finalize(
                        snapshot: self.rawTranscription,
                        refined: finalChunk
                    )
                    self.refinedText = currentRefinedText
                    let locallyCorrected = await self.dictionaryUseCase?.applyLocally(to: currentRefinedText) ?? currentRefinedText
                    guard !Task.isCancelled, self.sessionGeneration == generation else { return }
                    let outputText = self.ensureSentenceTerminator(locallyCorrected)
                    let refinementMs = Int(Date().timeIntervalSince(refinementStart) * 1000)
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
        hasCompletedOutput = true
        pendingOutput = text
        completeCallCount += 1
        logger.log(.debug, "completeWithText called", context: [
            "call_count": completeCallCount,
            "text_length": text.count
        ])
        refinedText = text
        recorderStatus = .done

        pasteAllowed = clipboardService.copy(text)
        // 超时降级先交付保存；AX 或合成粘贴挂起时只保留资源占用。
        if releaseDeadlineExpired { deliverPendingOutput() }
        if pasteAllowed { await pasteOutput(text) }
        pasteAllowed = false
        deliverPendingOutput()
        await muteGuard?.restore()
    }

    private func deliverPendingOutput() {
        guard let text = pendingOutput else { return }
        pendingOutput = nil
        cancelReleaseDeadline()
        isProcessing = false
        onComplete?(text)
    }

    private func pasteOutput(_ text: String) async {
        let prePasteContext = requiresFocusedApplicationValidation
            ? await accessibilityService?.focusedContextSnapshot() : nil
        guard pasteAllowed,
              !requiresFocusedApplicationValidation || (frontmostApplication != nil
                && accessibilityService?.focusedApplicationIdentity() == frontmostApplication
                && prePasteContext != nil && prePasteContext?.application == frontmostApplication) else { return }
        do {
            let didPostPaste = try await clipboardService.simulatePaste(
                beforePost: { @MainActor [weak self] in
                    guard let self, self.pasteAllowed else { return false }
                    guard self.requiresFocusedApplicationValidation else { return true }
                    guard self.frontmostApplication != nil,
                          self.accessibilityService?.focusedApplicationIdentity() == self.frontmostApplication else {
                        return false
                    }
                    if let prePasteContext {
                        guard let currentContext = await self.accessibilityService?.focusedContextSnapshot(),
                              currentContext == prePasteContext, self.pasteAllowed,
                              self.accessibilityService?.focusedApplicationIdentity() == self.frontmostApplication else {
                            return false
                        }
                    }
                    return true
                }
            )
            guard !Task.isCancelled, pasteAllowed else { return }
            if didPostPaste, let accessibilityService, let application = frontmostApplication {
                await beginPostPasteLearning(
                    pastedText: text,
                    application: application,
                    service: accessibilityService
                )
            }
            logger.log(.debug, "Pasted refined text", context: [
                "text_length": text.count,
                "text_changed_from_raw": text != rawTranscription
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
        guard generation == sessionGeneration, releaseDeadlineJob != nil, !releaseDeadlineExpired else { return }
        releaseDeadlineExpired = true
        if hasCompletedOutput {
            pasteAllowed = false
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
        try await task.value
    }

    private func cancelReleaseCompletionTask() {
        releaseCompletionTask?.cancel()
    }

    private func finishWithoutResult(generation: UInt64) async {
        guard generation == sessionGeneration, !hasCompletedOutput else { return }
        hasCompletedOutput = true
        cancelPendingProcessing()
        notifyRecognitionEnded()
        await muteGuard?.restore()
        recorderStatus = .idle
        isProcessing = false
        onNoResult?()
    }

    private func beginPostPasteLearning(
        pastedText: String,
        application: FocusedApplicationIdentity,
        service: any AccessibilityService
    ) async {
        guard let dictionaryUseCase,
              await dictionaryUseCase.isLearningEnabled(),
              !pastedText.isEmpty else { return }
        let generation = sessionGeneration
        postPasteObservationTask?.cancel()
        let observation = service.observeFocusedContext(for: .seconds(15), pollInterval: .milliseconds(150))
        let matcher = VoiceDictionaryMatcher()
        postPasteObservationTask = Task { [weak self] in
            var previous: FocusedContextSnapshot?
            var selectedContext: FocusedContextSnapshot?
            for await snapshot in observation {
                guard !Task.isCancelled, let self, self.sessionGeneration == generation else { return }
                guard let snapshot, snapshot.application == application else { return }
                guard let lastContext = previous else {
                    previous = snapshot
                    continue
                }
                guard lastContext.elementIdentifier == snapshot.elementIdentifier else { return }
                if let selectedContext, snapshot.selected.isEmpty,
                   let correction = Self.replacement(from: selectedContext, to: snapshot, in: pastedText, matcher: matcher) {
                    _ = await dictionaryUseCase.recordCorrection(source: correction.source, replacement: correction.replacement)
                    return
                }
                selectedContext = snapshot.selected.isEmpty ? nil : snapshot
                previous = snapshot
            }
        }
    }

    private static func replacement(
        from selected: FocusedContextSnapshot,
        to current: FocusedContextSnapshot,
        in pastedText: String,
        matcher: VoiceDictionaryMatcher
    ) -> (source: String, replacement: String)? {
        let source = selected.selected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isToken(source), pastedTextContains(source, in: pastedText, matcher: matcher) else { return nil }
        let oldWindow = Array(selected.prefix + selected.selected + selected.suffix)
        let newWindow = Array(current.prefix + current.selected + current.suffix)
        let commonPrefix = min(
            zip(oldWindow, newWindow).prefix(while: ==).count,
            selected.prefix.count
        )
        let remaining = min(oldWindow.count, newWindow.count) - commonPrefix
        guard remaining >= 0 else { return nil }
        var commonSuffix = 0
        let suffixLimit = min(remaining, selected.suffix.count)
        while commonSuffix < suffixLimit,
              oldWindow[oldWindow.count - commonSuffix - 1] == newWindow[newWindow.count - commonSuffix - 1] {
            commonSuffix += 1
        }
        let oldEnd = oldWindow.count - commonSuffix
        let newEnd = newWindow.count - commonSuffix
        let changedSource = String(oldWindow[commonPrefix..<oldEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        let replacement = String(newWindow[commonPrefix..<newEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: .punctuationCharacters)
        guard normalizedToken(changedSource) == normalizedToken(source),
              isToken(replacement), normalizedToken(replacement) != normalizedToken(source) else { return nil }
        return (source, replacement)
    }

    private static func pastedTextContains(_ token: String, in text: String, matcher: VoiceDictionaryMatcher) -> Bool {
        guard let range = text.range(of: token, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) else {
            return matcher.contains(source: token, in: text, allowingBoundedFuzzy: true)
        }
        guard isWordToken(token) else { return true }
        let prefix = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
        let suffix = range.upperBound < text.endIndex ? text[range.upperBound] : nil
        return !(prefix.map { $0.isLetter || $0.isNumber } ?? false)
            && !(suffix.map { $0.isLetter || $0.isNumber } ?? false)
    }

    private static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 64 && text.allSatisfy { $0.isLetter || $0.isNumber }
    }

    private static func isWordToken(_ text: String) -> Bool {
        text.allSatisfy { ($0.isLetter || $0.isNumber) && !$0.unicodeScalars.contains { $0.value >= 0x3400 && $0.value <= 0x9FFF } }
    }

    private static func normalizedToken(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
}
#endif
