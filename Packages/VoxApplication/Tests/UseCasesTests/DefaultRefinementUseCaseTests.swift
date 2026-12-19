import VoxCore
import VoxRefine
import XCTest
import Combine
import VoxLLM
import CoreModels
import VoxSpeech
import VoxWorkflow
import VoxKitBridge
@testable import UseCases

final class DefaultRefinementUseCaseTests: XCTestCase {
    func testRefineStreamingPassesThroughTranscriptionMetadata() async throws {
        let runner = CapturingRefinementRunner()
        let editing = CapturingEditingUseCase(initialText: "再看一下为什么有时候没有能够成功添加标点符号")
        let useCase = DefaultRefinementUseCase(runner: runner, editing: editing)

        let metadata = TranscriptionMetadata(
            type: .final,
            confidence: nil,
            locale: Locale(identifier: "zh-Hans")
        )

        let stream = useCase.refineStreaming(customPrompt: nil, transcriptionMetadata: metadata)
        for try await _ in stream {}

        XCTAssertEqual(runner.lastRefineStreamingRequest?.transcriptionMetadata?.locale?.identifier, "zh-Hans")
        XCTAssertEqual(
            runner.lastRefineStreamingRequest?.customPrompt,
            RefinementPromptContextPolicy.defaultRefinementInstruction
        )
    }

    func testAllRefinementEntryPointsApplyDefaultInstructionAndRespectCustomPrompt() async throws {
        let runner = CapturingRefinementRunner()
        let editing = CapturingEditingUseCase(initialText: "今晚哦不明晚")
        let useCase = DefaultRefinementUseCase(runner: runner, editing: editing)

        try await useCase.refine(customPrompt: nil)
        XCTAssertEqual(runner.lastRefineRequest?.customPrompt, RefinementPromptContextPolicy.defaultRefinementInstruction)

        try await useCase.refine(customPrompt: "显式指令")
        XCTAssertEqual(runner.lastRefineRequest?.customPrompt, "显式指令")

        try await useCase.refineSelection(range: NSRange(location: 0, length: 6), customPrompt: nil)
        XCTAssertEqual(runner.lastRefineRequest?.customPrompt, RefinementPromptContextPolicy.defaultRefinementInstruction)

        for try await _ in useCase.refineText("今晚哦不明晚", customPrompt: nil) {}
        XCTAssertEqual(runner.lastRefineStreamingRequest?.customPrompt, RefinementPromptContextPolicy.defaultRefinementInstruction)

        for try await _ in useCase.refineText("今晚哦不明晚", customPrompt: "流式显式指令") {}
        XCTAssertEqual(runner.lastRefineStreamingRequest?.customPrompt, "流式显式指令")

        let transcription = TranscriptionResult(text: "今晚哦不明晚", type: .final)
        try await useCase.refineWithTranscription(transcription, customPrompt: nil)
        XCTAssertEqual(runner.lastRefineRequest?.customPrompt, RefinementPromptContextPolicy.defaultRefinementInstruction)

        try await useCase.refineWithTranscription(transcription, customPrompt: "转写显式指令")
        XCTAssertEqual(runner.lastRefineRequest?.customPrompt, "转写显式指令")
    }
}

private final class CapturingRefinementRunner: RefineWorkflowRunning, @unchecked Sendable {
    var isConfigured: Bool { true }
    var activePreset: Preset { .default }
    var currentProviderType: LLMProviderType? { .appleIntelligence }
    var resolvedAnalysisRouting: [AnalysisStep: LLMProviderType] { [:] }
    var isContentAnalysisSkipped: Bool { true }

    private(set) var lastRefineRequest: RefinementRequest?
    private(set) var lastRefineStreamingRequest: RefinementRequest?

    func refine(_ request: RefinementRequest) async throws -> RefinementResponse {
        lastRefineRequest = request
        return RefinementResponse(
            originalText: request.text,
            refinedText: request.text,
            intentAnalysis: IntentAnalysis(),
            toneAnalysis: ToneAnalysis(),
            missingAnalysisSteps: []
        )
    }

    func refineStreaming(_ request: RefinementRequest) async throws -> AsyncThrowingStream<String, Error> {
        lastRefineStreamingRequest = request
        return AsyncThrowingStream { continuation in
            continuation.yield(request.text)
            continuation.finish()
        }
    }

    func cancel() {}
}

private final class CapturingEditingUseCase: EditingUseCase, @unchecked Sendable {
    private let currentTextSubject: CurrentValueSubject<String, Never>

    init(initialText: String) {
        self.currentTextSubject = CurrentValueSubject(initialText)
    }

    var currentText: String { currentTextSubject.value }

    var currentTextPublisher: AnyPublisher<String, Never> {
        currentTextSubject.eraseToAnyPublisher()
    }

    func applyEdit(range: CoreModels.TextRange, newText: String) throws {}

    func replaceAll(with text: String) throws {
        currentTextSubject.send(text)
    }

    func insert(_ text: String, at location: Int) throws {}

    func delete(range: CoreModels.TextRange) throws {}

    func append(_ text: String) throws {}

    func mergeRecentEdits() {}

    // MARK: - Voice Zone
    private(set) var voiceAnchorLocation: Int?
    private(set) var isVoiceZoneLocked: Bool = false
    func setVoiceAnchor(_ location: Int) { voiceAnchorLocation = location }
    func clearVoiceAnchor() { voiceAnchorLocation = nil }
    func setVoiceZoneLocked(_ locked: Bool) { isVoiceZoneLocked = locked }
    func replaceVoiceZone(with text: String) throws { currentTextSubject.send(text) }
}
