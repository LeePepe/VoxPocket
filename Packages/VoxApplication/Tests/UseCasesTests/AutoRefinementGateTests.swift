import XCTest
import Combine
import Synchronization
import CoreModels
import VoxCore
import VoxRefine
@testable import UseCases

final class AutoRefinementGateTests: XCTestCase {
    func testGateUpdatesThreadSafely() async {
        let gate = AutoRefinementGate(enabled: true)
        XCTAssertTrue(gate.isEnabled)
        gate.update(false)
        XCTAssertFalse(gate.isEnabled)
        await withTaskGroup(of: Void.self) { group in
            for idx in 0..<20 {
                group.addTask { gate.update(idx.isMultiple(of: 2)) }
            }
        }
        gate.update(true)
        XCTAssertTrue(gate.isEnabled)
    }

    func testStreamingCoordinatorSkipsLLMWhenGateDisabledAndPublishesRawSnapshot() async {
        let editing = DefaultEditingUseCase()
        let transcription = GateMockTranscriptionUseCase()
        let refinement = CountingGateRefinementUseCase()
        let gate = AutoRefinementGate(enabled: false)
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement,
            autoRefinementGate: gate
        )

        var received: [String] = []
        let bag = coordinator.refinedVoiceTextPublisher.sink { received.append($0) }
        defer { bag.cancel() }

        await coordinator.startStreaming()
        transcription.emit("原始转写内容")
        try? await Task.sleep(for: .milliseconds(40))
        await coordinator.stopStreaming()
        await coordinator.waitForCleanup()

        XCTAssertEqual(refinement.refineTextCallCount, 0)
        XCTAssertEqual(editing.currentText, "原始转写内容")
        XCTAssertEqual(received.last, "原始转写内容")
        XCTAssertNil(coordinator.lastRefinementDurationMs)
    }

    func testStreamingCoordinatorRecordsRefinementDurationWhenGateEnabled() async {
        let editing = DefaultEditingUseCase()
        let transcription = GateMockTranscriptionUseCase()
        let refinement = CountingGateRefinementUseCase(delay: .milliseconds(25))
        let gate = AutoRefinementGate(enabled: true)
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement,
            autoRefinementGate: gate
        )

        await coordinator.startStreaming()
        transcription.emit("待精炼文本")
        try? await Task.sleep(for: .milliseconds(5))
        await coordinator.stopStreaming()
        await coordinator.waitForCleanup()

        XCTAssertEqual(refinement.refineTextCallCount, 1)
        XCTAssertNotNil(coordinator.lastRefinementDurationMs)
        XCTAssertGreaterThanOrEqual(coordinator.lastRefinementDurationMs ?? -1, 15)
    }
}

private final class GateMockTranscriptionUseCase: TranscriptionUseCase, @unchecked Sendable {
    var liveTextPublisher: AnyPublisher<String, Never> { Empty().eraseToAnyPublisher() }
    var finalResultPublisher: AnyPublisher<VoxCore.TranscriptionResult, Error> { Empty().eraseToAnyPublisher() }
    var currentLanguage: Locale { Locale(identifier: "zh-Hans") }
    var supportedLanguages: [Locale] { [Locale(identifier: "zh-Hans")] }
    var snapshotGateActive: Bool = false
    private let subject = PassthroughSubject<String, Never>()
    var snapshotPublisher: AnyPublisher<String, Never> { subject.eraseToAnyPublisher() }
    func emit(_ text: String) { subject.send(text) }
    func setLanguage(_ locale: Locale) {}
    func commitCurrentTranscription() async throws {}
    func clearLiveText() {}
}

private final class CountingGateRefinementUseCase: RefinementUseCase, @unchecked Sendable {
    private let calls = Mutex(0)
    private let delay: Duration?

    init(delay: Duration? = nil) {
        self.delay = delay
    }

    var refineTextCallCount: Int { calls.withLock { $0 } }
    var state: RefinementState { .idle }
    var statePublisher: AnyPublisher<RefinementState, Never> { Just(.idle).eraseToAnyPublisher() }
    var isConfigured: Bool { true }
    var isExecutingOnDevice: Bool { false }
    func refine(customPrompt: String?) async throws {}
    func refineSelection(range: NSRange, customPrompt: String?) async throws {}
    func refineStreaming(customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func refineStreaming(customPrompt: String?, transcriptionMetadata: TranscriptionMetadata?) -> AsyncThrowingStream<RefinementEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func refineText(_ text: String, customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        calls.withLock { $0 += 1 }
        let delay = self.delay
        return AsyncThrowingStream { continuation in
            Task {
                if let delay {
                    try? await Task.sleep(for: delay)
                }
                continuation.yield(.chunk("refined:\(text)"))
                continuation.finish()
            }
        }
    }
    func cancel() {}
}
