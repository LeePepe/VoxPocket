#if os(macOS)
import Combine
import CoreModels
import Foundation
import PlatformAdapters
import Synchronization
import UIShared
import UseCases
import VoxCore
import VoxRefine
import VoxSpeech
import XCTest
@testable import PlatformUI

@MainActor
final class QuickRecordingTimingTests: XCTestCase {
    func testStreamingCoordinatorPathRecordsSingleTimingWithPostReleaseAsrAndLlmDuration() async throws {
        let timingStore = PipelineTimingStore()
        let recording = QuickTimingFakeRecordingUseCase()
        let transcription = QuickTimingFakeTranscriptionUseCase()
        let editing = DefaultEditingUseCase()
        let refinement = QuickTimingFakeRefinementUseCase(
            refineDelay: .milliseconds(45),
            refinedOutput: "流式精炼后的完整句子。",
            providerDisplayName: "Azure Foundry"
        )
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement,
            autoRefinementGate: AutoRefinementGate(enabled: true)
        )
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: FakeClipboardService(),
            streamingCoordinator: coordinator,
            autoRefinementGate: AutoRefinementGate(enabled: true),
            timingStore: timingStore,
            providerLabelsProvider: { (asr: "豆包 Seed-ASR", llm: "Azure Foundry") }
        )

        recording.onStop = {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                transcription.emitFinalAndSnapshot("流式原始转写")
            }
        }

        let completed = expectation(description: "quick streaming completed")
        viewModel.onComplete = { _ in completed.fulfill() }

        await viewModel.startRecording()
        recording.recognizeApple("流式原始转写")
        // 模拟用户说话期间经过 120ms，确保 asrDurationMs 不会把说话时长算进去
        try await Task.sleep(for: .milliseconds(120))
        await viewModel.stopRecording()
        await fulfillment(of: [completed], timeout: 3)

        XCTAssertEqual(timingStore.recentRecords.count, 1)
        let record = try XCTUnwrap(timingStore.latest)
        XCTAssertEqual(record.entryPoint, .quickRecording)
        XCTAssertNotNil(record.asrDurationMs)
        XCTAssertGreaterThanOrEqual(record.asrDurationMs ?? -1, 20)
        XCTAssertLessThan(record.asrDurationMs ?? 10_000, 110)
        XCTAssertNotNil(record.refinementDurationMs)
        XCTAssertGreaterThanOrEqual(record.refinementDurationMs ?? -1, 30)
        XCTAssertEqual(record.asrProviderLabel, "豆包 Seed-ASR")
        XCTAssertEqual(record.llmProviderLabel, "Azure Foundry")
    }

    func testStreamingCoordinatorPathRecordsNilRefinementWhenAutoRefinementDisabled() async throws {
        let timingStore = PipelineTimingStore()
        let recording = QuickTimingFakeRecordingUseCase()
        let transcription = QuickTimingFakeTranscriptionUseCase()
        let editing = DefaultEditingUseCase()
        let refinement = QuickTimingFakeRefinementUseCase(
            refineDelay: .milliseconds(40),
            refinedOutput: "不应被调用",
            providerDisplayName: "Azure Foundry"
        )
        let gate = AutoRefinementGate(enabled: false)
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement,
            autoRefinementGate: gate
        )
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: FakeClipboardService(),
            streamingCoordinator: coordinator,
            autoRefinementGate: gate,
            timingStore: timingStore,
            providerLabelsProvider: { (asr: "Apple Speech", llm: "Azure Foundry") }
        )

        recording.onStop = {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(20))
                transcription.emitFinalAndSnapshot("关闭精炼时的原文")
            }
        }

        let completed = expectation(description: "quick streaming no-refine completed")
        viewModel.onComplete = { _ in completed.fulfill() }

        await viewModel.startRecording()
        recording.recognizeApple("关闭精炼时的原文")
        await viewModel.stopRecording()
        await fulfillment(of: [completed], timeout: 3)

        XCTAssertEqual(timingStore.recentRecords.count, 1)
        let record = try XCTUnwrap(timingStore.latest)
        XCTAssertEqual(record.entryPoint, .quickRecording)
        XCTAssertNotNil(record.asrDurationMs)
        XCTAssertNil(record.refinementDurationMs)
        XCTAssertEqual(record.asrProviderLabel, "Apple Speech")
        XCTAssertNil(record.llmProviderLabel)
        XCTAssertEqual(record.refinementDetailLine, "最近精炼：跳过")
    }

    func testNonStreamingFallbackPathRecordsSingleTimingExcludingSpeakingTime() async throws {
        let timingStore = PipelineTimingStore()
        let recording = QuickTimingFakeRecordingUseCase()
        let transcription = QuickTimingFakeTranscriptionUseCase()
        let refinement = QuickTimingFakeRefinementUseCase(
            refineDelay: .milliseconds(50),
            refinedOutput: "非流式精炼完成文本。",
            providerDisplayName: "Apple Intelligence"
        )
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: FakeClipboardService(),
            streamingCoordinator: nil,
            autoRefinementGate: AutoRefinementGate(enabled: true),
            timingStore: timingStore,
            providerLabelsProvider: { (asr: "Azure Batch", llm: "Apple Intelligence") }
        )

        recording.onStop = {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(30))
                transcription.emitFinalAndSnapshot("非流式原始文本")
            }
        }

        let completed = expectation(description: "quick non-streaming completed")
        viewModel.onComplete = { _ in completed.fulfill() }

        await viewModel.startRecording()
        recording.recognizeApple("非流式原始文本")
        // 说话持续 150ms，松手收敛约 30ms；验证 asrDurationMs 只计松手后收敛，不包含说话时长
        try await Task.sleep(for: .milliseconds(150))
        await viewModel.stopRecording()
        await fulfillment(of: [completed], timeout: 3)

        XCTAssertEqual(timingStore.recentRecords.count, 1)
        let record = try XCTUnwrap(timingStore.latest)
        XCTAssertEqual(record.entryPoint, .quickRecording)
        XCTAssertGreaterThanOrEqual(record.asrDurationMs ?? -1, 20)
        XCTAssertLessThan(record.asrDurationMs ?? 10_000, 120)
        XCTAssertGreaterThanOrEqual(record.refinementDurationMs ?? -1, 35)
        XCTAssertEqual(record.asrProviderLabel, "Azure Batch")
        XCTAssertEqual(record.llmProviderLabel, "Apple Intelligence")
    }

    func testCompleteWithTextPastesBeforePublishingTimingStoreAndDoneStatus() async throws {
        let timingStore = PipelineTimingStore()
        let recording = QuickTimingFakeRecordingUseCase()
        let transcription = QuickTimingFakeTranscriptionUseCase()
        let refinement = QuickTimingFakeRefinementUseCase(
            refineDelay: .milliseconds(25),
            refinedOutput: "优先粘贴再更新界面。",
            providerDisplayName: "Azure Foundry"
        )
        let eventOrder = TestEventRecorder()
        let clipboard = QuickTimingOrderRecordingClipboardService(eventOrder: eventOrder)
        let viewModel = QuickRecordingViewModel(
            recordingUseCase: recording,
            transcriptionUseCase: transcription,
            refinementUseCase: refinement,
            clipboardService: clipboard,
            streamingCoordinator: nil,
            autoRefinementGate: AutoRefinementGate(enabled: true),
            timingStore: timingStore,
            providerLabelsProvider: { (asr: "豆包 Seed-ASR", llm: "Azure Foundry") }
        )

        var cancellables = Set<AnyCancellable>()
        timingStore.$recentRecords
            .dropFirst()
            .sink { records in
                if !records.isEmpty {
                    eventOrder.append("timing.recorded")
                }
            }
            .store(in: &cancellables)
        viewModel.$recorderStatus
            .dropFirst()
            .sink { status in
                if status == .done {
                    eventOrder.append("status.done")
                }
            }
            .store(in: &cancellables)

        recording.onStop = {
            Task { @MainActor in
                transcription.emitFinalAndSnapshot("原始文本")
            }
        }

        let completed = expectation(description: "quick paste priority completed")
        viewModel.onReadyToDismissPanel = {
            eventOrder.append("panel.dismiss")
        }
        viewModel.onComplete = { _ in
            eventOrder.append("onComplete")
            completed.fulfill()
        }

        await viewModel.startRecording()
        recording.recognizeApple("原始文本")
        await viewModel.stopRecording()
        await fulfillment(of: [completed], timeout: 3)

        let order = eventOrder.values
        let copyIndex = try XCTUnwrap(order.firstIndex(of: "clipboard.copy"))
        let pasteIndex = try XCTUnwrap(order.firstIndex(of: "clipboard.paste"))
        let dismissIndex = try XCTUnwrap(order.firstIndex(of: "panel.dismiss"))
        let doneIndex = try XCTUnwrap(order.firstIndex(of: "status.done"))
        let timingIndex = try XCTUnwrap(order.firstIndex(of: "timing.recorded"))
        let completeIndex = try XCTUnwrap(order.firstIndex(of: "onComplete"))

        XCTAssertLessThan(copyIndex, pasteIndex)
        XCTAssertLessThan(pasteIndex, dismissIndex)
        XCTAssertLessThan(dismissIndex, doneIndex)
        XCTAssertLessThan(pasteIndex, timingIndex)
        XCTAssertLessThan(timingIndex, completeIndex)

        XCTAssertEqual(timingStore.recentRecords.count, 1)
        let record = try XCTUnwrap(timingStore.latest)
        XCTAssertEqual(record.entryPoint, .quickRecording)
        XCTAssertNotNil(record.asrDurationMs)
        XCTAssertNotNil(record.refinementDurationMs)
        XCTAssertEqual(record.asrProviderLabel, "豆包 Seed-ASR")
        XCTAssertEqual(record.llmProviderLabel, "Azure Foundry")
        XCTAssertEqual(viewModel.recorderStatus, .done)
        XCTAssertEqual(viewModel.refinedText, "优先粘贴再更新界面。")
    }
}

private final class QuickTimingOrderRecordingClipboardService: ClipboardService, @unchecked Sendable {
    private let eventOrder: TestEventRecorder
    private let changeCounter = Mutex(0)
    private let copiedStorage = Mutex<String?>(nil)

    init(eventOrder: TestEventRecorder) {
        self.eventOrder = eventOrder
    }

    var hasText: Bool { copiedStorage.withLock { $0 != nil } }
    var pasteboardChangeCount: Int? { changeCounter.withLock { $0 } }

    @discardableResult
    func copy(_ text: String) -> Bool {
        copiedStorage.withLock { $0 = text }
        changeCounter.withLock { $0 += 1 }
        eventOrder.append("clipboard.copy")
        return true
    }

    func paste() -> String? { copiedStorage.withLock { $0 } }
    func clear() { copiedStorage.withLock { $0 = nil } }

    func simulatePaste() async throws {
        eventOrder.append("clipboard.paste")
    }

    func simulatePaste(beforePost: (@MainActor @Sendable () async -> Bool)?) async throws -> Bool {
        guard await (beforePost?() ?? true), !Task.isCancelled else { return false }
        eventOrder.append("clipboard.paste")
        return true
    }
}

private final class QuickTimingFakeRecordingUseCase: QuickRecordingUseCase, @unchecked Sendable {
    private let stateSubject = CurrentValueSubject<RecordingState, Never>(.idle)
    private let sessionLock = Mutex<(sessionID: UUID, hasSpeech: Bool)>((UUID(), false))
    var onStop: (@Sendable () -> Void)?

    var state: RecordingState { stateSubject.value }
    var statePublisher: AnyPublisher<RecordingState, Never> { stateSubject.eraseToAnyPublisher() }
    var audioLevelPublisher: AnyPublisher<Float, Never> { Empty().eraseToAnyPublisher() }

    func recognizeApple(_ text: String) {
        let nonEmpty = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sessionLock.withLock { $0.hasSpeech = $0.hasSpeech || nonEmpty }
    }

    func prepareQuickRecording() throws {
        sessionLock.withLock { $0 = (UUID(), false) }
    }

    func freezeQuickRecordingRelease() throws -> QuickRecordingReleaseSnapshot {
        let snap = sessionLock.withLock { $0 }
        return QuickRecordingReleaseSnapshot(sessionID: snap.sessionID, hasRecognizedSpeech: snap.hasSpeech)
    }

    func completeQuickRecordingRelease(_ snapshot: QuickRecordingReleaseSnapshot) async throws {
        if snapshot.hasRecognizedSpeech {
            onStop?()
        }
        stateSubject.send(.idle)
    }

    func startRecording() async throws {
        stateSubject.send(.recording(duration: 0))
    }

    func stopRecording() async throws {
        onStop?()
        stateSubject.send(.idle)
    }

    func pauseRecording() {}
    func resumeRecording() {}
    func cancelRecording() { stateSubject.send(.idle) }
    func checkPermission() async -> Bool { true }
    func requestPermission() async -> Bool { true }
}

private final class QuickTimingFakeTranscriptionUseCase: TranscriptionUseCase, @unchecked Sendable {
    private let liveSubject = CurrentValueSubject<String, Never>("")
    private let finalSubject = PassthroughSubject<TranscriptionResult, Error>()
    private let snapshotSubject = PassthroughSubject<String, Never>()
    private let gate = Mutex(false)

    var liveTextPublisher: AnyPublisher<String, Never> { liveSubject.eraseToAnyPublisher() }
    var finalResultPublisher: AnyPublisher<TranscriptionResult, Error> { finalSubject.eraseToAnyPublisher() }
    var snapshotPublisher: AnyPublisher<String, Never> { snapshotSubject.eraseToAnyPublisher() }
    var currentLanguage: Locale { Locale(identifier: "zh-Hans") }
    var supportedLanguages: [Locale] { [Locale(identifier: "zh-Hans")] }
    var snapshotGateActive: Bool {
        get { gate.withLock { $0 } }
        set { gate.withLock { $0 = newValue } }
    }

    func setLanguage(_ locale: Locale) { _ = locale }
    func commitCurrentTranscription() async throws {}
    func clearLiveText() { liveSubject.send("") }

    func emitFinalAndSnapshot(_ text: String) {
        liveSubject.send(text)
        let result = TranscriptionResult(
            text: text,
            type: .final,
            confidence: 0.99,
            timestamp: Date(),
            locale: Locale(identifier: "zh-Hans")
        )
        finalSubject.send(result)
        if snapshotGateActive {
            snapshotSubject.send(text)
        }
    }
}

private final class QuickTimingFakeRefinementUseCase: RefinementUseCase, @unchecked Sendable {
    private let refineDelay: Duration
    private let refinedOutput: String
    let providerDisplayName: String?

    init(refineDelay: Duration, refinedOutput: String, providerDisplayName: String?) {
        self.refineDelay = refineDelay
        self.refinedOutput = refinedOutput
        self.providerDisplayName = providerDisplayName
    }

    var state: RefinementState { .idle }
    var statePublisher: AnyPublisher<RefinementState, Never> { Just(.idle).eraseToAnyPublisher() }
    var isConfigured: Bool { true }
    var isExecutingOnDevice: Bool { providerDisplayName == "Apple Intelligence" }

    func refine(customPrompt: String?) async throws {}
    func refineSelection(range: NSRange, customPrompt: String?) async throws {}

    func refineStreaming(customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        refineStreaming(customPrompt: customPrompt, transcriptionMetadata: nil)
    }

    func refineStreaming(
        customPrompt: String?,
        transcriptionMetadata: TranscriptionMetadata?
    ) -> AsyncThrowingStream<RefinementEvent, Error> {
        let delay = refineDelay
        let output = refinedOutput
        return AsyncThrowingStream { continuation in
            Task {
                try? await Task.sleep(for: delay)
                continuation.yield(.chunk(output))
                continuation.finish()
            }
        }
    }

    func refineText(_ text: String, customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        let delay = refineDelay
        let output = refinedOutput
        return AsyncThrowingStream { continuation in
            Task {
                try? await Task.sleep(for: delay)
                continuation.yield(.chunk(output))
                continuation.finish()
            }
        }
    }

    func cancel() {}
}
#endif
