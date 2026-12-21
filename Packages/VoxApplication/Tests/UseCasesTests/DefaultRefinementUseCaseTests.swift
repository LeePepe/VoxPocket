import VoxCore
import VoxRefine
import XCTest
import Combine
import VoxLLM
import CoreModels
import Persistence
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

    func testOpenAICompatibleProviderIsTreatedAsOffDeviceAndGatesDictionaryHintsOnCloudOptIn() async throws {
        let runner = CapturingRefinementRunner(providerType: .openAICompatible)
        let editing = CapturingEditingUseCase(initialText: "请测试自定义词表")
        let dictionary = StubVoiceDictionaryUseCase(
            entries: [.hotword(phrase: "VoxPocket", aliases: ["沃克斯"])],
            cloudHotwordsEnabled: false
        )
        let useCase = DefaultRefinementUseCase(
            runner: runner,
            editing: editing,
            dictionaryUseCase: dictionary
        )

        XCTAssertFalse(useCase.isExecutingOnDevice)
        XCTAssertEqual(useCase.providerDisplayName, "OpenAI 兼容网关")

        // 默认关闭云端词表热词开关时，即使是 OpenAI-compatible 网关也不得发送词表上下文（宪法 IV）
        try await useCase.refine(customPrompt: nil)
        XCTAssertNil(runner.lastRefineRequest?.context)

        // 用户显式开启 opt-in 开关后才放行词表热词
        await dictionary.setCloudHotwordsEnabled(true)
        try await useCase.refine(customPrompt: nil)
        XCTAssertEqual(runner.lastRefineRequest?.context?.matchedHotwords.map(\.phrase), ["VoxPocket"])
    }
}

private final class CapturingRefinementRunner: RefineWorkflowRunning, @unchecked Sendable {
    var isConfigured: Bool { true }
    var activePreset: Preset { .default }
    let currentProviderType: LLMProviderType?
    var resolvedAnalysisRouting: [AnalysisStep: LLMProviderType] { [:] }
    var isContentAnalysisSkipped: Bool { true }

    private(set) var lastRefineRequest: RefinementRequest?
    private(set) var lastRefineStreamingRequest: RefinementRequest?

    init(providerType: LLMProviderType? = .appleIntelligence) {
        self.currentProviderType = providerType
    }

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

private actor StubVoiceDictionaryUseCase: VoiceDictionaryUseCase {
    private var entries: [VoiceDictionaryEntry]
    private var cloudHotwordsEnabled: Bool

    init(entries: [VoiceDictionaryEntry], cloudHotwordsEnabled: Bool) {
        self.entries = entries
        self.cloudHotwordsEnabled = cloudHotwordsEnabled
    }

    func isLearningEnabled() async -> Bool { false }
    func setLearningEnabled(_ enabled: Bool) async { _ = enabled }
    func isCloudHotwordsEnabled() async -> Bool { cloudHotwordsEnabled }
    func setCloudHotwordsEnabled(_ enabled: Bool) async { cloudHotwordsEnabled = enabled }
    func listEntries() async -> [VoiceDictionaryEntry] { entries }
    func clearAll() async { entries = [] }
    func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? { nil }
    func undo(_ entry: VoiceDictionaryEntry) async { _ = entry }
    func suppress(source: String) async { _ = source }
    func topMatches(in text: String) async -> [VoiceDictionaryEntry] { [] }
    func applyLocally(to text: String) async -> String { text }
}
