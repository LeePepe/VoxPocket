import Combine
import Foundation
import Network
import Persistence
import Synchronization
import VoxCore
import VoxKitBridge
import VoxLLM
import VoxRefine
import VoxSpeech
import VoxWorkflow
import XCTest
@testable import UseCases

/// 回归测试：验证 OpenAI 兼容网关通过 SSE 逐 token 增量返回时，
/// `RefineWorkflowRunner.refineStreaming` → `DefaultRefinementUseCase.refineText`
/// → `DefaultStreamingInputCoordinator` 全链路输出完整累计文本而非单个末尾标点「。」。
final class OpenAICompatibleStreamingRefinementRegressionTests: XCTestCase {
    @MainActor
    func testOpenAICompatibleSSEStreamingProducesFullRefinedTextThroughCoordinator() async throws {
        let sseChunks = ["今天", "天气", "真好", "。"]
        let server = try LoopbackSSEServer(deltas: sseChunks)
        defer { server.stop() }

        let port = try await server.waitForPort()
        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:\(port)/v1")!,
            model: "synthetic-test-model",
            apiKey: nil,
            timeoutInterval: 10
        )
        let preset = StagePresetMapping.preset(
            settings: .init(speech: .appleSpeech, convergence: .localOnly, refinement: .openAICompatible),
            batchConfigured: false,
            realtimeConfigured: false,
            azureTextConfigured: false
        )
        let runner = RefineWorkflowRunner(
            preset: preset,
            configuration: WorkflowExecutionConfiguration(openAICompatibleLLMConfig: config),
            azureTextConfigured: false,
            openAICompatibleConfigured: true
        )

        // 1. 直接验证 RefineWorkflowRunner.refineStreaming 发射累计快照而非裸 delta。
        let runnerStream = try await runner.refineStreaming(
            RefinementRequest(text: "今天天气真好", customPrompt: "润色文本")
        )
        var runnerSnapshots: [String] = []
        for try await chunk in runnerStream {
            runnerSnapshots.append(chunk)
        }
        XCTAssertEqual(runnerSnapshots, ["今天", "今天天气", "今天天气真好", "今天天气真好。"])

        // 2. 验证完整链路：RefineWorkflowRunner → DefaultRefinementUseCase → DefaultStreamingInputCoordinator。
        let editing = DefaultEditingUseCase()
        let transcription = SyntheticSnapshotTranscriptionUseCase()
        let refinement = DefaultRefinementUseCase(runner: runner, editing: editing)
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement,
            stopTimeout: .seconds(5)
        )

        var emittedOutputs: [String] = []
        let subscription = coordinator.refinedVoiceTextPublisher.sink { emittedOutputs.append($0) }
        defer { subscription.cancel() }

        await coordinator.startStreaming()
        transcription.emitSnapshot("今天天气真好")
        await coordinator.stopStreaming()
        await coordinator.waitForCleanup()

        XCTAssertEqual(editing.currentText, "今天天气真好。")
        XCTAssertEqual(emittedOutputs.last, "今天天气真好。")
        XCTAssertNotEqual(editing.currentText, "。")
    }

    @MainActor
    func testCoordinatorFallsBackToRawWhenShortSentenceStreamCollapsesToPurePunctuation() async throws {
        let server = try LoopbackSSEServer(deltas: ["。"])
        defer { server.stop() }

        let port = try await server.waitForPort()
        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:\(port)/v1")!,
            model: "synthetic-test-model",
            apiKey: nil,
            timeoutInterval: 10
        )
        let preset = StagePresetMapping.preset(
            settings: .init(speech: .appleSpeech, convergence: .localOnly, refinement: .openAICompatible),
            batchConfigured: false,
            realtimeConfigured: false,
            azureTextConfigured: false
        )
        let runner = RefineWorkflowRunner(
            preset: preset,
            configuration: WorkflowExecutionConfiguration(openAICompatibleLLMConfig: config),
            azureTextConfigured: false,
            openAICompatibleConfigured: true
        )
        let editing = DefaultEditingUseCase()
        let transcription = SyntheticSnapshotTranscriptionUseCase()
        let refinement = DefaultRefinementUseCase(runner: runner, editing: editing)
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement,
            stopTimeout: .seconds(5)
        )

        await coordinator.startStreaming()
        transcription.emitSnapshot("今天天气真好")
        await coordinator.stopStreaming()
        await coordinator.waitForCleanup()

        XCTAssertEqual(editing.currentText, "今天天气真好")
    }

    @MainActor
    func testStopStreamingReusesLastPublishedLocalDictionaryOutputWithoutDuplicatePublish() async throws {
        let server = try LoopbackSSEServer(deltas: ["测试", "文本", "。"])
        defer { server.stop() }

        let port = try await server.waitForPort()
        let config = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:\(port)/v1")!,
            model: "synthetic-test-model",
            apiKey: nil,
            timeoutInterval: 10
        )
        let preset = StagePresetMapping.preset(
            settings: .init(speech: .appleSpeech, convergence: .localOnly, refinement: .openAICompatible),
            batchConfigured: false,
            realtimeConfigured: false,
            azureTextConfigured: false
        )
        let runner = RefineWorkflowRunner(
            preset: preset,
            configuration: WorkflowExecutionConfiguration(openAICompatibleLLMConfig: config),
            azureTextConfigured: false,
            openAICompatibleConfigured: true
        )
        let editing = DefaultEditingUseCase()
        let transcription = SyntheticSnapshotTranscriptionUseCase()
        let refinement = DefaultRefinementUseCase(runner: runner, editing: editing)
        let dictionary = CountingLocalDictionaryUseCase(replacement: ("测试文本", "示例文本"))
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement,
            stopTimeout: .seconds(5),
            dictionaryUseCase: dictionary
        )

        var emittedOutputs: [String] = []
        let subscription = coordinator.refinedVoiceTextPublisher.sink { emittedOutputs.append($0) }
        defer { subscription.cancel() }

        await coordinator.startStreaming()
        transcription.emitSnapshot("测试文本")
        await coordinator.stopStreaming()
        await coordinator.waitForCleanup()

        // 3 个增量 chunk：每个 chunk 调一次 applyLocally + publish；stopStreaming 识别已发布相同终稿后不再重复调用。
        XCTAssertEqual(editing.currentText, "示例文本。")
        XCTAssertEqual(emittedOutputs, ["测试", "示例文本", "示例文本。"])
        XCTAssertEqual(dictionary.applyCallCount, 3)
    }
}

private final class CountingLocalDictionaryUseCase: VoiceDictionaryUseCase, @unchecked Sendable {
    private let replacement: (String, String)
    private let count = Mutex(0)

    init(replacement: (String, String)) {
        self.replacement = replacement
    }

    var applyCallCount: Int { count.withLock { $0 } }

    func isLearningEnabled() async -> Bool { false }
    func setLearningEnabled(_ enabled: Bool) async {}
    func recordCorrection(source: String, replacement: String) async -> VoiceDictionaryEntry? { nil }
    func undo(_ entry: VoiceDictionaryEntry) async {}
    func suppress(source: String) async {}
    func topMatches(in text: String) async -> [VoiceDictionaryEntry] { [] }
    func applyLocally(to text: String) async -> String {
        count.withLock { $0 += 1 }
        return text.replacingOccurrences(of: replacement.0, with: replacement.1)
    }
    func updateEntry(_ entry: VoiceDictionaryEntry) async -> VoiceDictionaryEntry? { entry }
    func deleteEntry(id: UUID) async {}
    func clearAll() async {}
    func syncStatus() async -> VoiceDictionarySyncStatus { .idle }
    func syncNow() async -> VoiceDictionarySyncStatus { .idle }
}

/// 轻量本机 loopback (`127.0.0.1`) HTTP SSE 测试服务，零外网依赖、零弹窗。
// Sendable: test-only loopback server; mutable state is guarded by Mutex and listener callbacks serialize on a dedicated queue.
private final class LoopbackSSEServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "voxpocket.tests.loopback-sse-server")
    private let deltas: [String]
    private let state = Mutex<PortState>(.waiting([]))

    private enum PortState {
        case waiting([CheckedContinuation<UInt16, Error>])
        case ready(UInt16)
        case failed(Error)
    }

    init(deltas: [String]) throws {
        self.deltas = deltas
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: parameters)
        self.listener.stateUpdateHandler = { [weak self] newState in
            self?.handleListenerState(newState)
        }
        self.listener.newConnectionHandler = { [weak self] connection in
            self?.handleConnection(connection)
        }
        self.listener.start(queue: queue)
    }

    func waitForPort() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let immediate: Result<UInt16, Error>? = state.withLock { current in
                switch current {
                case .ready(let port):
                    return .success(port)
                case .failed(let error):
                    return .failure(error)
                case .waiting(var waiters):
                    waiters.append(continuation)
                    current = .waiting(waiters)
                    return nil
                }
            }
            if let immediate {
                continuation.resume(with: immediate)
            }
        }
    }

    func stop() {
        listener.cancel()
    }

    private func handleListenerState(_ newState: NWListener.State) {
        switch newState {
        case .ready:
            guard let port = listener.port?.rawValue else { return }
            let waiters: [CheckedContinuation<UInt16, Error>] = state.withLock { current in
                if case .waiting(let list) = current {
                    current = .ready(port)
                    return list
                }
                return []
            }
            for waiter in waiters {
                waiter.resume(returning: port)
            }
        case .failed(let error):
            let waiters: [CheckedContinuation<UInt16, Error>] = state.withLock { current in
                if case .waiting(let list) = current {
                    current = .failed(error)
                    return list
                }
                return []
            }
            for waiter in waiters {
                waiter.resume(throwing: error)
            }
        default:
            break
        }
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        readRequestAndRespond(connection: connection, buffer: Data())
    }

    private func readRequestAndRespond(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }
            if Self.hasCompleteHTTPRequest(accumulated) || isComplete {
                self.sendSSEResponse(over: connection)
            } else {
                self.readRequestAndRespond(connection: connection, buffer: accumulated)
            }
        }
    }

    private static func hasCompleteHTTPRequest(_ data: Data) -> Bool {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: separator) else { return false }
        let headerData = data[..<headerEnd.lowerBound]
        let headerText = String(decoding: headerData, as: UTF8.self)
        var contentLength = 0
        for line in headerText.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "content-length" {
                contentLength = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyCount = data.count - headerEnd.upperBound
        return bodyCount >= contentLength
    }

    private func sendSSEResponse(over connection: NWConnection) {
        var frames: [Data] = [
            Data(
                (
                    "HTTP/1.1 200 OK\r\n"
                        + "Content-Type: text/event-stream; charset=utf-8\r\n"
                        + "Cache-Control: no-cache\r\n"
                        + "Connection: close\r\n\r\n"
                ).utf8
            )
        ]
        for delta in deltas {
            let escaped = delta
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let frame = "data: {\"choices\":[{\"delta\":{\"content\":\"\(escaped)\"},\"finish_reason\":null}]}\n\n"
            frames.append(Data(frame.utf8))
        }
        frames.append(Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n".utf8))
        frames.append(Data("data: [DONE]\n\n".utf8))
        sendFrames(frames, index: 0, over: connection)
    }

    private func sendFrames(_ frames: [Data], index: Int, over connection: NWConnection) {
        guard index < frames.count else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        connection.send(content: frames[index], completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                connection.cancel()
                return
            }
            self.queue.asyncAfter(deadline: .now() + .milliseconds(10)) {
                self.sendFrames(frames, index: index + 1, over: connection)
            }
        })
    }
}

// Sendable: test-only Combine bridge; gate state is guarded by Mutex and subjects are driven from MainActor test code.
private final class SyntheticSnapshotTranscriptionUseCase: TranscriptionUseCase, @unchecked Sendable {
    private let liveTextSubject = CurrentValueSubject<String, Never>("")
    private let finalResultSubject = PassthroughSubject<TranscriptionResult, Error>()
    private let snapshotSubject = PassthroughSubject<String, Never>()
    private let gateActive = Mutex(false)

    var liveTextPublisher: AnyPublisher<String, Never> { liveTextSubject.eraseToAnyPublisher() }
    var finalResultPublisher: AnyPublisher<TranscriptionResult, Error> { finalResultSubject.eraseToAnyPublisher() }
    var snapshotPublisher: AnyPublisher<String, Never> { snapshotSubject.eraseToAnyPublisher() }
    var currentLanguage: Locale { Locale(identifier: "zh-Hans") }
    var supportedLanguages: [Locale] { [Locale(identifier: "zh-Hans")] }
    var snapshotGateActive: Bool {
        get { gateActive.withLock { $0 } }
        set { gateActive.withLock { $0 = newValue } }
    }

    func emitSnapshot(_ text: String) {
        liveTextSubject.send(text)
        snapshotSubject.send(text)
    }

    func setLanguage(_ locale: Locale) {}
    func commitCurrentTranscription() async throws {}
    func clearLiveText() { liveTextSubject.send("") }
}
