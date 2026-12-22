import Combine
import CoreModels
import Foundation
import Persistence
import PlatformAdapters
import Preferences
import UseCases
import VoxCore
import VoxRefine
import XCTest
@testable import UIShared

@MainActor
final class PipelineTimingStoreTests: XCTestCase {
    func testRingBufferKeepsNewestFirstAndEnforcesCapacityAndClear() {
        let store = PipelineTimingStore(capacity: 10)
        XCTAssertNil(store.latest)
        XCTAssertTrue(store.recentRecords.isEmpty)

        for index in 1...12 {
            store.record(PipelineTimingRecord(
                timestamp: Date(timeIntervalSince1970: TimeInterval(index * 60)),
                entryPoint: index.isMultiple(of: 2) ? .workspace : .quickRecording,
                asrDurationMs: index * 100,
                refinementDurationMs: index * 50,
                asrProviderLabel: "豆包 Seed-ASR",
                llmProviderLabel: "Azure Foundry"
            ))
        }

        XCTAssertEqual(store.recentRecords.count, 10)
        XCTAssertEqual(store.latest?.asrDurationMs, 1200)
        XCTAssertEqual(store.recentRecords.first?.asrDurationMs, 1200)
        XCTAssertEqual(store.recentRecords.last?.asrDurationMs, 300)

        store.clear()
        XCTAssertNil(store.latest)
        XCTAssertTrue(store.recentRecords.isEmpty)
    }

    func testActiveProviderLabelsSanitizeWhitespaceWithoutLeakingEmptyStrings() {
        let store = PipelineTimingStore()
        XCTAssertNil(store.activeASRLabel)
        XCTAssertNil(store.activeLLMLabel)

        store.updateActiveProviderLabels(asr: "  豆包 Seed-ASR  ", llm: " 本地网关 ")
        XCTAssertEqual(store.activeASRLabel, "豆包 Seed-ASR")
        XCTAssertEqual(store.activeLLMLabel, "本地网关")

        store.updateActiveProviderLabels(asr: "   ", llm: nil)
        XCTAssertNil(store.activeASRLabel)
        XCTAssertNil(store.activeLLMLabel)
    }

    func testWorkspaceViewModelRecordsExactSingleTimingWithAutoRefinementEnabled() async throws {
        let timingStore = PipelineTimingStore()
        let useCase = TimingFakeCaptureAndTodoUseCase()
        let editing = DefaultEditingUseCase()
        let recording = TimingFakeRecordingUseCase(stopDelay: .milliseconds(35))
        let refinement = TimingFakeRefinementUseCase(
            refineDelay: .milliseconds(45),
            refinedOutput: "精炼后的待办文本。",
            editing: editing,
            providerDisplayName: "Azure Foundry"
        )
        let vm = VoxWorkspaceViewModel(
            useCase: useCase,
            preferencesStore: TimingInMemoryPreferencesStore(),
            defaultCaptureMode: .text,
            recordingUseCase: recording,
            editingUseCase: editing,
            refinementUseCase: refinement,
            autoRefinementGate: AutoRefinementGate(enabled: true),
            timingStore: timingStore,
            providerLabelsProvider: { (asr: "豆包 Seed-ASR", llm: "Azure Foundry") }
        )

        await vm.startCaptureAndWait()
        try editing.replaceAll(with: "原始转写内容")
        await vm.completeCapture(deviceSource: .mac)

        XCTAssertEqual(timingStore.recentRecords.count, 1)
        let record = try XCTUnwrap(timingStore.latest)
        XCTAssertEqual(record.entryPoint, .workspace)
        XCTAssertGreaterThanOrEqual(record.asrDurationMs ?? -1, 20)
        XCTAssertGreaterThanOrEqual(record.refinementDurationMs ?? -1, 30)
        XCTAssertEqual(record.asrProviderLabel, "豆包 Seed-ASR")
        XCTAssertEqual(record.llmProviderLabel, "Azure Foundry")
    }

    func testWorkspaceViewModelRecordsNilRefinementWhenAutoRefinementDisabled() async throws {
        let timingStore = PipelineTimingStore()
        let useCase = TimingFakeCaptureAndTodoUseCase()
        let editing = DefaultEditingUseCase()
        let recording = TimingFakeRecordingUseCase(stopDelay: .milliseconds(25))
        let refinement = TimingFakeRefinementUseCase(
            refineDelay: .milliseconds(40),
            refinedOutput: "不应该执行",
            editing: editing,
            providerDisplayName: "Apple Intelligence"
        )
        let vm = VoxWorkspaceViewModel(
            useCase: useCase,
            preferencesStore: TimingInMemoryPreferencesStore(),
            defaultCaptureMode: .text,
            recordingUseCase: recording,
            editingUseCase: editing,
            refinementUseCase: refinement,
            autoRefinementGate: AutoRefinementGate(enabled: false),
            timingStore: timingStore,
            providerLabelsProvider: { (asr: "Apple Speech", llm: "Apple Intelligence") }
        )

        await vm.startCaptureAndWait()
        try editing.replaceAll(with: "关闭精炼后的原文")
        await vm.completeCapture(deviceSource: .mac)

        XCTAssertEqual(timingStore.recentRecords.count, 1)
        let record = try XCTUnwrap(timingStore.latest)
        XCTAssertEqual(record.entryPoint, .workspace)
        XCTAssertNotNil(record.asrDurationMs)
        XCTAssertGreaterThanOrEqual(record.asrDurationMs ?? -1, 15)
        XCTAssertNil(record.refinementDurationMs)
        XCTAssertEqual(record.asrProviderLabel, "Apple Speech")
        XCTAssertNil(record.llmProviderLabel)
        XCTAssertEqual(record.refinementDetailLine, "最近精炼：跳过")
        XCTAssertEqual(refinement.refineCallCount, 0)
    }
}

private actor TimingFakeCaptureAndTodoUseCase: VoiceCaptureAndTodoUseCase {
    private var captures: [VoiceCapture] = []
    private var todos: [VoiceTodo] = []

    func recordCompletedCapture(
        mode: CaptureMode,
        rawTranscript: String,
        refinedText: String,
        localAudioFileName: String?,
        durationSeconds: TimeInterval,
        deviceSource: DeviceSource
    ) async throws -> (capture: VoiceCapture, todo: VoiceTodo?) {
        let capture = VoiceCapture(
            mode: mode,
            rawTranscript: rawTranscript,
            refinedText: refinedText,
            localAudioFileName: localAudioFileName,
            durationSeconds: durationSeconds,
            deviceSource: deviceSource,
            state: .completed
        )
        captures.append(capture)
        return (capture, nil)
    }

    func recordFailedCapture(
        mode: CaptureMode,
        stage: FailureStage,
        reason: String,
        rawTranscript: String,
        localAudioFileName: String?,
        durationSeconds: TimeInterval,
        deviceSource: DeviceSource
    ) async throws -> VoiceCapture {
        VoiceCapture(mode: mode, rawTranscript: rawTranscript, state: .failed(stage: stage, reason: reason))
    }

    func retryCapture(id: UUID, targetMode: CaptureMode?) async throws -> (capture: VoiceCapture, todo: VoiceTodo?) {
        (captures[0], nil)
    }

    func convertCaptureToTodo(captureID: UUID) async throws -> VoiceTodo { todos[0] }
    func updateTodo(_ todo: VoiceTodo) async throws -> VoiceTodo { todo }
    func runTodoWithAI(todoID: UUID, project: ProjectBinding, template: AIRunnerTemplate) async throws -> VoiceTodo { todos[0] }
    func markTodoDone(todoID: UUID) async throws -> VoiceTodo { todos[0] }
    func deleteCapture(id: UUID) async throws {}
    func deleteTodo(id: UUID) async throws {}
    func fetchCaptures() async throws -> [VoiceCapture] { captures }
    func fetchTodos() async throws -> [VoiceTodo] { todos }
}

private final class TimingFakeRecordingUseCase: RecordingUseCase, @unchecked Sendable {
    private let stateSubject = CurrentValueSubject<RecordingState, Never>(.idle)
    private let stopDelay: Duration

    init(stopDelay: Duration) {
        self.stopDelay = stopDelay
    }

    var state: RecordingState { stateSubject.value }
    var statePublisher: AnyPublisher<RecordingState, Never> { stateSubject.eraseToAnyPublisher() }
    var audioLevelPublisher: AnyPublisher<Float, Never> { Empty().eraseToAnyPublisher() }

    func startRecording() async throws {
        stateSubject.send(.recording(duration: 0))
    }

    func stopRecording() async throws {
        try? await Task.sleep(for: stopDelay)
        stateSubject.send(.idle)
    }

    func pauseRecording() {}
    func resumeRecording() {}
    func cancelRecording() { stateSubject.send(.idle) }
    func checkPermission() async -> Bool { true }
    func requestPermission() async -> Bool { true }
}

private final class TimingFakeRefinementUseCase: RefinementUseCase, @unchecked Sendable {
    private let refineDelay: Duration
    private let refinedOutput: String
    private let editing: EditingUseCase
    let providerDisplayName: String?
    private(set) var refineCallCount = 0

    init(
        refineDelay: Duration,
        refinedOutput: String,
        editing: EditingUseCase,
        providerDisplayName: String?
    ) {
        self.refineDelay = refineDelay
        self.refinedOutput = refinedOutput
        self.editing = editing
        self.providerDisplayName = providerDisplayName
    }

    var state: RefinementState { .idle }
    var statePublisher: AnyPublisher<RefinementState, Never> { Just(.idle).eraseToAnyPublisher() }
    var isConfigured: Bool { true }
    var isExecutingOnDevice: Bool { providerDisplayName == "Apple Intelligence" }

    func refine(customPrompt: String?) async throws {
        _ = customPrompt
        refineCallCount += 1
        try? await Task.sleep(for: refineDelay)
        try editing.replaceAll(with: refinedOutput)
    }

    func refineSelection(range: NSRange, customPrompt: String?) async throws {}
    func refineStreaming(customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func refineText(_ text: String, customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func cancel() {}
}

private actor TimingInMemoryPreferencesStore: PreferencesStore {
    private var storage: [PreferencesKey: Data] = [:]
    func getValue<T: Codable & Sendable>(for key: PreferencesKey) async -> T? {
        guard let data = storage[key] else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    func getValue<T: Codable & Sendable>(for key: PreferencesKey, default defaultValue: T) async -> T {
        if let existing: T = await getValue(for: key) { return existing }
        await setValue(defaultValue, for: key)
        return defaultValue
    }
    func setValue<T: Codable & Sendable>(_ value: T, for key: PreferencesKey) async {
        storage[key] = try? JSONEncoder().encode(value)
    }
    func removeValue(for key: PreferencesKey) async {
        storage.removeValue(forKey: key)
    }
}
