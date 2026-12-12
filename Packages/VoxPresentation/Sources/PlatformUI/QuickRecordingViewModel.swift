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
    private var frontmostApplication: FocusedApplicationIdentity?
    private let requiresFocusedApplicationValidation: Bool

    private var cancellables = Set<AnyCancellable>()
    private var streamingTask: Task<Void, Never>?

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

    public var isStartingRecording: Bool {
        isStartingRecordingInternal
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
        frontmostApplication: FocusedApplicationIdentity? = nil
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
        self.frontmostApplication = frontmostApplication
        self.requiresFocusedApplicationValidation = accessibilityService != nil

        bindUseCases()
    }

    // MARK: - 绑定 UseCase 发布者

    private func bindUseCases() {
        recordingUseCase.statePublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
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
                guard let self, !self.isDiscardingRelease else { return }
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
                    guard let self, !self.isDiscardingRelease else { return }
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
        // 允许从 .error 状态重试
        if recorderStatus == .error {
            recorderStatus = .idle
            errorMessage = nil
        }
        guard recorderStatus == .idle, !isStartingRecordingInternal else {
            logger.debug("Start recording ignored because recorder is busy")
            return
        }
        isStartingRecordingInternal = true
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
                await stopRecording()
            }
        } catch {
            notifyRecognitionEnded()
            await cleanupFailedStart()
            isStartingRecordingInternal = false
            shouldStopAfterStart = false
            if isDiscardingRelease {
                recorderStatus = .idle
                onNoResult?()
            } else {
                errorMessage = error.localizedDescription
                recorderStatus = .error
                logger.warning("Start recording failed: \(error.localizedDescription)")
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
        try await recordingUseCase.startRecording()
        await muteGuard?.muteAfterCueCompletion()
        recorderStatus = .listening
        sessionStartTime = Date()
        logger.debug("Recording started")
        if let coordinator = streamingCoordinator, !isDiscardingRelease {
            await coordinator.startStreaming()
            if isDiscardingRelease { coordinator.cancel() }
        }
    }

    private func cleanupFailedStart() async {
        cancelPendingProcessing()
        guard let control = recordingUseCase as? any QuickRecordingUseCase,
              let snapshot = releaseSnapshot ?? (try? control.freezeQuickRecordingRelease()) else { return }
        let discard = QuickRecordingReleaseSnapshot(sessionID: snapshot.sessionID, hasRecognizedSpeech: false)
        try? await control.completeQuickRecordingRelease(discard)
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
    public func prepareQuickRecordingRelease() -> Bool {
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
                finalResultCapture?.armDeadline()
            } else {
                isDiscardingRelease = true
                cancelPendingProcessing()
            }
            return snapshot.hasRecognizedSpeech
        } catch {
            releasePreparationError = error
            cancelFinalResultCapture()
            return false
        }
    }

    public func stopRecording() async {
        guard isStartingRecordingInternal || recorderStatus == .listening, !isProcessing else { return }
        do {
            prepareQuickRecordingRelease()
            if isStartingRecordingInternal {
                shouldStopAfterStart = true
                return
            }
            if let releasePreparationError { throw releasePreparationError }
            guard let snapshot = releaseSnapshot else { return }
            isProcessing = true
            recordingStopTime = Date()
            recorderStatus = .transcribing
            if snapshot.hasRecognizedSpeech {
                try await finishEligibleRecording(snapshot)
            } else {
                try await discardEmptyRecording(snapshot)
            }
        } catch {
            notifyRecognitionEnded()
            cancelPendingProcessing()
            await muteGuard?.restore()
            errorMessage = error.localizedDescription
            recorderStatus = .error
            isProcessing = false
        }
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
        guard let control = recordingUseCase as? any QuickRecordingUseCase else { return }
        let liveSnapshot = liveTranscription
        guard let finalResult = finalResultCapture else { throw CancellationError() }
        defer { cancelFinalResultCapture() }
        try await control.completeQuickRecordingRelease(snapshot)
        await muteGuard?.restore()
        try Task.checkCancellation()
        let captured = finalResult.capturedText ?? ""
        rawTranscription = captured.isEmpty
            ? await waitForCompletedTranscription(finalResultTask: finalResult.task, liveSnapshot: liveSnapshot)
            : captured
        try Task.checkCancellation()
        notifyRecognitionEnded()
        recordTranscriptionCompletion()
        guard !rawTranscription.isEmpty else {
            streamingCoordinator?.cancel()
            await muteGuard?.restore()
            recorderStatus = .idle
            isProcessing = false
            onNoResult?()
            return
        }
        recorderStatus = .refining
        if let coordinator = streamingCoordinator {
            await coordinator.stopStreaming()
            await completeWithText(ensureSentenceTerminator(refinedText.isEmpty ? rawTranscription : refinedText))
        } else {
            try await transcriptionUseCase.commitCurrentTranscription()
            await performRefinement()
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
        cancelFinalResultCapture()
        streamingTask?.cancel()
        streamingTask = nil
        streamingCoordinator?.cancel()
        refinementUseCase.cancel()
    }

    public func cancelRecording() async {
        notifyRecognitionEnded()
        streamingTask?.cancel()
        streamingTask = nil
        streamingCoordinator?.cancel()
        refinementUseCase.cancel()
        await muteGuard?.restore()

        if recorderStatus == .listening, let control = recordingUseCase as? any QuickRecordingUseCase,
           let snapshot = try? control.freezeQuickRecordingRelease() {
            let discard = QuickRecordingReleaseSnapshot(sessionID: snapshot.sessionID, hasRecognizedSpeech: false)
            try? await control.completeQuickRecordingRelease(discard)
        }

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
            try? await Task.sleep(for: .seconds(pollInterval))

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

    private func performRefinement() async {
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

        streamingTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await event in stream {
                    guard !Task.isCancelled else { break }
                    switch event {
                    case .chunk(let text):
                        // chunk 是累积的完整文本，直接替换
                        self.refinedText = text
                    case .state:
                        break
                    }
                }

                if !Task.isCancelled {
                    let matches = await self.dictionaryUseCase?.topMatches(in: self.refinedText) ?? []
                    let locallyCorrected = self.applyDictionaryMatches(self.refinedText, matches: matches)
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
                    await self.completeWithText(outputText)
                } else if !self.rawTranscription.isEmpty && !Task.isCancelled {
                    let matches = await self.dictionaryUseCase?.topMatches(in: self.rawTranscription) ?? []
                    let locallyCorrectedRaw = self.applyDictionaryMatches(self.rawTranscription, matches: matches)
                    self.isProcessing = false
                    await self.completeWithText(self.ensureSentenceTerminator(locallyCorrectedRaw))
                }
            } catch {
                guard !Task.isCancelled else {
                    self.isProcessing = false
                    await self.muteGuard?.restore()
                    self.onNoResult?()
                    return
                }
                await self.muteGuard?.restore()
                // 优化失败，使用本地词典修正后的原始转录
                let localMatches = await self.dictionaryUseCase?.topMatches(in: self.rawTranscription) ?? []
                let locallyCorrectedRaw = self.applyDictionaryMatches(self.rawTranscription, matches: localMatches)
                let outputText = self.ensureSentenceTerminator(locallyCorrectedRaw)
                self.logger.log(.debug, "Refinement failed, fallback to raw transcription", context: [
                    "raw_length": self.rawTranscription.count,
                    "output_length": outputText.count,
                    "text_changed": outputText != self.rawTranscription
                ])
                await self.completeWithText(outputText)
            }
        }
    }

    private func applyDictionaryMatches(_ text: String, matches: [VoiceDictionaryEntry]) -> String {
        let original = text
        var result = original
        var replacements: [(Int, Int, String)] = []
        for match in matches.sorted(by: { $0.source.count > $1.source.count }) {
            let source = match.source
            let wordLike = source.allSatisfy { $0.isLetter || $0.isNumber }
                && !source.unicodeScalars.contains { $0.value >= 0x3400 && $0.value <= 0x9FFF }
            var searchOffset = 0
            while searchOffset < original.count,
                  let range = original.range(of: source, options: [.caseInsensitive], range: original.index(original.startIndex, offsetBy: searchOffset)..<original.endIndex, locale: nil) {
                let lower = original.distance(from: original.startIndex, to: range.lowerBound)
                let upper = original.distance(from: original.startIndex, to: range.upperBound)
                let prefix = lower > 0 ? original[original.index(original.startIndex, offsetBy: lower - 1)] : nil
                let suffix = upper < original.count ? original[original.index(original.startIndex, offsetBy: upper)] : nil
                if !wordLike || !((prefix?.isLetter == true || prefix?.isNumber == true) || (suffix?.isLetter == true || suffix?.isNumber == true)) {
                    replacements.append((lower, upper, match.replacement))
                }
                searchOffset = upper
            }
        }
        var accepted: [(Int, Int, String)] = []
        for replacement in replacements.sorted(by: {
            if $0.0 != $1.0 { return $0.0 < $1.0 }
            return ($0.1 - $0.0) > ($1.1 - $1.0)
        }) {
            guard accepted.last?.1 ?? -1 <= replacement.0 else { continue }
            accepted.append(replacement)
        }
        for (lower, upper, replacement) in accepted.reversed() {
            let start = original.index(original.startIndex, offsetBy: lower)
            let end = original.index(original.startIndex, offsetBy: upper)
            result.replaceSubrange(start..<end, with: replacement)
        }
        return result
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
    private func completeWithText(_ text: String) async {
        guard !isDiscardingRelease else { return }
        completeCallCount += 1
        logger.log(.debug, "completeWithText called", context: [
            "call_count": completeCallCount,
            "text_length": text.count
        ])
        guard !text.isEmpty else {
            await muteGuard?.restore()
            recorderStatus = .idle
            isProcessing = false
            return
        }

        refinedText = text
        recorderStatus = .done

        clipboardService.copy(text)

        let canPaste = !requiresFocusedApplicationValidation || (frontmostApplication != nil
            && accessibilityService?.focusedApplicationIdentity() == frontmostApplication)
        guard canPaste else {
            isProcessing = false
            await muteGuard?.restore()
            onComplete?(text)
            return
        }

        let correctionSnapshot = await accessibilityService?.focusedContextSnapshot()
        do {
            let didPostPaste = try await clipboardService.simulatePaste(
                beforePost: { @MainActor [weak self] in
                    guard let self else { return false }
                    guard self.requiresFocusedApplicationValidation else { return true }
                    guard self.frontmostApplication != nil,
                          self.accessibilityService?.focusedApplicationIdentity() == self.frontmostApplication else {
                        return false
                    }
                    guard let captured = correctionSnapshot else { return true }
                    guard let expected = await self.accessibilityService?.focusedContextSnapshot() else { return false }
                    guard expected.application == captured.application,
                          expected.elementIdentifier == captured.elementIdentifier,
                          expected.prefix == captured.prefix,
                          expected.selected == captured.selected,
                          expected.suffix == captured.suffix else { return false }
                    return true
                }
            )
            guard !Task.isCancelled else {
                isProcessing = false
                await muteGuard?.restore()
                return
            }
            if didPostPaste, let dictionaryUseCase, let snapshot = correctionSnapshot,
               snapshot.application == frontmostApplication,
               snapshot.selected.count <= 1200,
               !snapshot.selected.isEmpty,
               let selected = Optional(snapshot.selected),
               selected != text, !selected.isEmpty,
               selected.trimmingCharacters(in: .punctuationCharacters) != text.trimmingCharacters(in: .punctuationCharacters) {
                let replacement = text.trimmingCharacters(in: .punctuationCharacters)
                if !replacement.isEmpty {
                    _ = await dictionaryUseCase.recordCorrection(source: selected, replacement: replacement)
                }
            }
            logger.log(.debug, "Pasted refined text", context: [
                "text_length": text.count,
                "text_changed_from_raw": text != rawTranscription
            ])
        } catch {
            logger.log(.debug, "Paste simulation failed", context: [
                "error": error.localizedDescription
            ])
        }

        isProcessing = false
        await muteGuard?.restore()
        onComplete?(text)
    }
}
#endif
