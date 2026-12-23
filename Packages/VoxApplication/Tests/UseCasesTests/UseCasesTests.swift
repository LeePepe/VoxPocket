import VoxCore
import VoxKitBridge
import XCTest
import Combine
@testable import UseCases
import VoxSpeech
import CoreModels
import LokiKit
import Synchronization
import Persistence
import Preferences

final class UseCasesTests: XCTestCase {
    @MainActor
    func testIncrementalRequestsAndDictionaryOnCompletedAndDivergentStop() async throws {
        let transcription = GatedSnapshotTranscriptionUseCase()
        let editing = DefaultEditingUseCase()
        let requests = AsyncStream<String>.makeStream()
        let refinement = ControlledStreamingRefinement(isExecutingOnDevice: true) { requests.continuation.yield($0) }
        let suite = "StreamingDictionaryTests.\(UUID())"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let preferences = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: suite)!)
        let dictionary = DefaultVoiceDictionaryUseCase(store: VoiceDictionaryStore(fileURL: nil), preferences: preferences)
        for _ in 0..<2 { _ = await dictionary.recordCorrection(source: "alpha", replacement: "beta") }
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing, transcription: transcription, refinement: refinement, dictionaryUseCase: dictionary
        )
        var request = requests.stream.makeAsyncIterator()
        let previews = AsyncStream<String>.makeStream()
        let subscription = coordinator.refinedVoiceTextPublisher.sink { _ = previews.continuation.yield($0) }
        defer { subscription.cancel() }
        var preview = previews.stream.makeAsyncIterator()
        let prefix = "Prior. Recent. alpha."
        await coordinator.startStreaming()
        transcription.emitSnapshot(prefix)
        let first = await request.next()
        XCTAssertEqual(first, prefix)
        refinement.complete(prefix, with: prefix)
        await coordinator.waitForCleanup()

        let delta = " " + String(repeating: "界", count: 599)
        transcription.emitSnapshot(prefix + delta + " alpha")
        let second = await request.next()
        XCTAssertEqual(second, delta)
        XCTAssertTrue(refinement.prompt(for: delta)?.contains(" Recent. alpha.") == true)
        XCTAssertFalse(refinement.prompt(for: delta)?.contains("Prior.") == true)
        refinement.send("短", for: delta)
        let firstPreview = await preview.next()
        XCTAssertEqual(firstPreview, "Prior. Recent. beta.")
        let shortPreview = await preview.next()
        XCTAssertEqual(shortPreview, "Prior. Recent. beta. 短")
        refinement.complete(delta, with: String(delta.dropFirst()))
        let tail = await request.next()
        XCTAssertEqual(tail, " alpha")
        refinement.complete(" alpha", with: "alpha!")
        await coordinator.stopStreaming()
        XCTAssertEqual(editing.currentText, "Prior. Recent. beta." + delta + " beta!")

        try editing.replaceAll(with: "")
        await coordinator.startStreaming()
        let raw = "alpha " + String(repeating: "界", count: 80)
        transcription.emitSnapshot(raw)
        let fallback = await request.next()
        XCTAssertEqual(fallback, raw)
        refinement.complete(raw, with: "短")
        await coordinator.stopStreaming()
        XCTAssertEqual(editing.currentText, "beta " + String(repeating: "界", count: 80))
    }

    @MainActor
    func testStopStreamingWaitsForInFlightFinalRefinement() async {
        let source = LiveResultTranscriptionCoordinator()
        let editing = DefaultEditingUseCase(initialText: "已有内容\n")
        let transcription = DefaultTranscriptionUseCase(coordinator: source, editing: editing)
        let started = expectation(description: "Final refinement started")
        let refinement = ControlledStreamingRefinement { _ in started.fulfill() }
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing, transcription: transcription, refinement: refinement
        )
        var outputs: [String] = []
        let subscription = coordinator.refinedVoiceTextPublisher.sink { outputs.append($0) }
        defer { subscription.cancel() }
        await coordinator.startStreaming()
        source.sendFinalText("前半句，还有后半句")
        await fulfillment(of: [started], timeout: 1)
        let cancellationsBeforeStop = refinement.cancelCount

        let completion = Task {
            try? await Task.sleep(for: .milliseconds(150))
            refinement.complete("前半句，还有后半句", with: "前半句，还有后半句。")
        }
        await coordinator.stopStreaming()
        await completion.value

        XCTAssertEqual(editing.currentText, "已有内容\n前半句，还有后半句。")
        XCTAssertEqual(outputs.last, "前半句，还有后半句。")
        XCTAssertEqual(refinement.cancelCount, cancellationsBeforeStop)
        XCTAssertFalse(transcription.snapshotGateActive)
        XCTAssertFalse(editing.isVoiceZoneLocked)
        XCTAssertNil(editing.voiceAnchorLocation)
    }

    @MainActor
    func testStopStreamingRejectsSnapshotCallbackAfterStopBegins() async {
        let editing = DefaultEditingUseCase(initialText: "已有内容\n")
        let transcription = GatedSnapshotTranscriptionUseCase()
        let refinement = ControlledStreamingRefinement { _ in
            XCTFail("refinement must not start after stop")
        }
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing, transcription: transcription, refinement: refinement
        )
        await coordinator.startStreaming()
        await coordinator.stopStreaming()
        XCTAssertFalse(transcription.snapshotGateActive)
        await coordinator.startStreaming()
        XCTAssertTrue(transcription.snapshotGateActive)
        await coordinator.stopStreaming()
        XCTAssertFalse(transcription.snapshotGateActive)
        XCTAssertEqual(refinement.cancelCount, 0)
        XCTAssertEqual(editing.currentText, "已有内容\n")
    }

    @MainActor
    func testStopStreamingTimeoutPreservesLatestSnapshotInsteadOfEarlierRefinement() async {
        let source = LiveResultTranscriptionCoordinator()
        let editing = DefaultEditingUseCase(initialText: "已有内容\n")
        let transcription = DefaultTranscriptionUseCase(coordinator: source, editing: editing)
        let firstStarted = expectation(description: "Earlier snapshot started")
        let finalStarted = expectation(description: "Final snapshot started")
        let refinement = ControlledStreamingRefinement { snapshot in
            if snapshot == "前半句" { firstStarted.fulfill() } else { finalStarted.fulfill() }
        }
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing, transcription: transcription, refinement: refinement,
            stopTimeout: .milliseconds(100)
        )
        let earlierOutput = expectation(description: "Earlier refinement published")
        var outputs: [String] = []
        let subscription = coordinator.refinedVoiceTextPublisher.sink {
            outputs.append($0)
            if $0 == "前半句。" { earlierOutput.fulfill() }
        }
        defer { subscription.cancel() }
        await coordinator.startStreaming()
        source.sendFinalText("前半句")
        await fulfillment(of: [firstStarted], timeout: 1)
        refinement.complete("前半句", with: "前半句。")
        await fulfillment(of: [earlierOutput], timeout: 1)
        source.sendFinalText("前半句，还有后半句")
        await fulfillment(of: [finalStarted], timeout: 1)
        let cancellationsBeforeStop = refinement.cancelCount

        let start = ContinuousClock.now
        await coordinator.stopStreaming()

        XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        XCTAssertEqual(editing.currentText, "已有内容\n前半句，还有后半句")
        XCTAssertEqual(outputs.last, "前半句，还有后半句")
        XCTAssertEqual(refinement.cancelCount, cancellationsBeforeStop + 1)
        XCTAssertTrue(refinement.cancelledSnapshots.contains("前半句，还有后半句"))
        XCTAssertFalse(editing.isVoiceZoneLocked)
        XCTAssertNil(editing.voiceAnchorLocation)
        let countAfterStop = outputs.count
        refinement.complete("前半句，还有后半句", with: "迟到的结果")
        await Task.yield()
        XCTAssertEqual(editing.currentText, "已有内容\n前半句，还有后半句")
        XCTAssertEqual(outputs.count, countAfterStop)
    }

    @MainActor
    func testStopStreamingReturnsAtDeadlineWhenRefinementIgnoresCancellation() async {
        let source = LiveResultTranscriptionCoordinator()
        let editing = DefaultEditingUseCase(initialText: "已有内容\n")
        let transcription = DefaultTranscriptionUseCase(coordinator: source, editing: editing)
        let started = expectation(description: "Non-cooperative refinement started")
        let refinement = NonCooperativeStreamingRefinement { started.fulfill() }
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement,
            stopTimeout: .milliseconds(100)
        )

        await coordinator.startStreaming()
        source.sendFinalText("未完成语音")
        await fulfillment(of: [started], timeout: 1)

        let cancellationsBeforeStop = refinement.cancelCount
        let start = ContinuousClock.now
        await coordinator.stopStreaming()
        let elapsed = start.duration(to: .now)

        XCTAssertLessThan(elapsed, .seconds(1))
        XCTAssertEqual(refinement.cancelCount, cancellationsBeforeStop + 1)
        XCTAssertEqual(editing.currentText, "已有内容\n未完成语音")
        XCTAssertFalse(transcription.snapshotGateActive)
        XCTAssertFalse(editing.isVoiceZoneLocked)
        XCTAssertNil(editing.voiceAnchorLocation)

        refinement.finish("未完成语音。")
        await Task.yield()
    }

    @MainActor
    func testStopStreamingFallsBackWhenLatestRefinementFailsAfterPartialOutput() async {
        let source = LiveResultTranscriptionCoordinator()
        let editing = DefaultEditingUseCase()
        let transcription = DefaultTranscriptionUseCase(coordinator: source, editing: editing)
        let started = expectation(description: "Refinement started")
        let refinement = ControlledStreamingRefinement { _ in started.fulfill() }
        let logger = FakeTranscriptionLogger()
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing, transcription: transcription, refinement: refinement, logger: logger
        )
        let partialOutput = expectation(description: "Partial refinement published")
        var outputs: [String] = []
        let subscription = coordinator.refinedVoiceTextPublisher.sink {
            outputs.append($0)
            if $0 == "前半句。" { partialOutput.fulfill() }
        }
        defer { subscription.cancel() }
        await coordinator.startStreaming()
        source.sendFinalText("前半句，还有后半句")
        await fulfillment(of: [started], timeout: 1)
        refinement.send("前半句。", for: "前半句，还有后半句")
        await fulfillment(of: [partialOutput], timeout: 1)
        let completion = Task {
            try? await Task.sleep(for: .milliseconds(150))
            refinement.fail("前半句，还有后半句")
        }

        await coordinator.stopStreaming()
        await completion.value

        XCTAssertEqual(editing.currentText, "前半句，还有后半句")
        XCTAssertEqual(outputs.last, "前半句，还有后半句")
        XCTAssertTrue(logger.messages.contains("refinement_stream_failed"))
        XCTAssertFalse(logger.messages.joined().contains("synthetic-error-canary"))
        XCTAssertFalse(editing.isVoiceZoneLocked)
        XCTAssertNil(editing.voiceAnchorLocation)
    }

    func testLiveTranscriptionIsNotLoggedOrPublishedAsFinal() {
        let coordinator = LiveResultTranscriptionCoordinator()
        let logger = FakeTranscriptionLogger()
        let useCase = DefaultTranscriptionUseCase(coordinator: coordinator, editing: FakeEditingUseCase(), logger: logger)
        var snapshots: [String] = []
        var live: [String] = []
        let snapshotSubscription = useCase.snapshotPublisher.sink { snapshots.append($0) }
        let liveSubscription = useCase.liveTextPublisher.sink { live.append($0) }
        defer { snapshotSubscription.cancel(); liveSubscription.cancel() }
        let text = "SYNTHETIC_PRIVATE_SENTINEL"
        coordinator.sendLiveText(text)
        coordinator.sendLiveText(text + " continued")
        XCTAssertTrue(snapshots.isEmpty)
        XCTAssertEqual(live.last, text + " continued")
        coordinator.sendFinalText(text)
        XCTAssertEqual(snapshots, [text])
        XCTAssertFalse(logger.messages.contains { $0.contains(text) })
        XCTAssertTrue(logger.messages.contains { $0.contains("chars=") })
    }

    func testRecordingOperationsAreSerialized() async throws {
        let coordinator = FakeTranscriptionCoordinator()
        let useCase = DefaultRecordingUseCase(coordinator: coordinator)

        async let startTask: Void = useCase.startRecording()
        await coordinator.waitUntilStartBegins()

        async let stopTask: Void = useCase.stopRecording()
        try await Task.sleep(nanoseconds: 100_000_000)
        let stopObservedBeforeStartFinished = await coordinator.hasStopBeenObserved()
        XCTAssertFalse(stopObservedBeforeStartFinished)

        await coordinator.finishStart()

        _ = try await startTask
        _ = try await stopTask

        let stopObservedAfterStartFinished = await coordinator.hasStopBeenObserved()
        XCTAssertTrue(stopObservedAfterStartFinished)
        let overlap = await coordinator.didStopRunDuringStart()
        XCTAssertFalse(overlap)
    }

    func testLiveTextPublisherDeduplicatesConsecutiveIdenticalTexts() async {
        let coordinator = LiveResultTranscriptionCoordinator()
        let useCase = DefaultTranscriptionUseCase(
            coordinator: coordinator,
            editing: FakeEditingUseCase()
        )

        var values: [String] = []
        let cancellable = useCase.liveTextPublisher.sink { values.append($0) }
        defer { cancellable.cancel() }

        coordinator.sendLiveText("你好")
        coordinator.sendLiveText("你好")
        coordinator.sendLiveText("你好世界")
        coordinator.sendLiveText("你好世界")
        coordinator.sendLiveText("你好世界！")
        await Task.yield()

        XCTAssertEqual(values, ["", "你好", "你好世界", "你好世界！"])
    }

    func testStartRecordingFallsBackWhenPrimaryModelIsStillLoading() async throws {
        let primary = ModelLoadingTranscriptionCoordinator(state: .loading)
        let fallback = NamedTranscriptionCoordinator(name: "fallback")
        let useCase = DefaultRecordingUseCase(coordinator: primary, fallbackCoordinator: fallback)

        try await useCase.startRecording()
        try await useCase.stopRecording()

        let primaryEvents = await primary.events()
        let fallbackEvents = await fallback.events()
        XCTAssertEqual(primaryEvents, [])
        XCTAssertEqual(fallbackEvents, ["start:zh-Hans", "stop"])
    }

    func testStartRecordingDoesNotBlockWhenCoordinatorAllowsStartDuringModelLoading() async throws {
        let coordinator = DeferredModelLoadingTranscriptionCoordinator(state: .loading)
        let useCase = DefaultRecordingUseCase(coordinator: coordinator)

        try await useCase.startRecording()
        try await useCase.stopRecording()

        let events = await coordinator.events()
        XCTAssertEqual(events, ["start:zh-Hans", "stop"])
    }

    func testStartRecordingThrowsWhenCoordinatorBlocksStartDuringModelLoadingWithoutFallback() async throws {
        let coordinator = ModelLoadingTranscriptionCoordinator(state: .loading)
        let useCase = DefaultRecordingUseCase(coordinator: coordinator)

        do {
            try await useCase.startRecording()
            XCTFail("Expected startRecording() to throw when loading blocks recording")
        } catch let error as VoxError {
            XCTAssertEqual(error.localizedDescription, "转录失败：本地模型正在初始化，请稍候再试")
        }
    }

    func testEmojiPrefixUTF16VoiceAnchorPreservesMultiScalarPrefixAndAlignsSurrogates() async throws {
        let prefix = "🤖 AI 助手 👍🏽 👩‍💻："
        XCTAssertNotEqual(prefix.count, (prefix as NSString).length)
        let editing = DefaultEditingUseCase(initialText: prefix)
        let coordinator = LiveResultTranscriptionCoordinator()
        let transcription = DefaultTranscriptionUseCase(coordinator: coordinator, editing: editing)
        let refinement = PassthroughStreamingRefinementUseCase()
        let streaming = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement
        )

        await streaming.startStreaming()
        XCTAssertEqual(editing.voiceAnchorLocation, (prefix as NSString).length)

        coordinator.sendFinalText("第一段语音")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(editing.currentText, prefix + "第一段语音。")

        coordinator.sendFinalText("第一段语音，加上第二段")
        try await Task.sleep(for: .milliseconds(30))
        await streaming.stopStreaming()
        XCTAssertEqual(editing.currentText, prefix + "第一段语音，加上第二段。")

        // Verify mid-surrogate / mid-composed-sequence anchor alignment in replaceVoiceZone
        let surrogateText = "A🤖B"
        let surrogateEditing = DefaultEditingUseCase(initialText: surrogateText)
        // UTF-16 offset 2 is inside "🤖" (which spans UTF-16 [1, 3))
        surrogateEditing.setVoiceAnchor(2)
        try surrogateEditing.replaceVoiceZone(with: "尾")
        XCTAssertEqual(surrogateEditing.currentText, "A尾")

        // Verify mid-composed-character-sequence (skin-tone + ZWJ emoji) alignment
        let composedText = "Hi👍🏽👩‍💻End"
        let composedEditing = DefaultEditingUseCase(initialText: composedText)
        // "Hi" = 2 UTF-16 units; "👍🏽" spans UTF-16 [2, 6); offset 4 is between thumbs-up and skin-tone modifier
        composedEditing.setVoiceAnchor(4)
        try composedEditing.replaceVoiceZone(with: "OK")
        XCTAssertEqual(composedEditing.currentText, "HiOK")

        // "👩‍💻" spans UTF-16 [6, 11); offset 8 is inside the ZWJ sequence
        let zwjEditing = DefaultEditingUseCase(initialText: composedText)
        zwjEditing.setVoiceAnchor(8)
        try zwjEditing.replaceVoiceZone(with: "OK")
        XCTAssertEqual(zwjEditing.currentText, "Hi👍🏽OK")
    }

    @MainActor
    func testMultiSentenceFinalSnapshotWithMidSentencePunctuationTriggersSingleRefineRequest() async throws {
        let transcription = GatedSnapshotTranscriptionUseCase()
        let editing = DefaultEditingUseCase()
        let receivedRequests = Mutex<[String]>([])
        let refinement = ControlledStreamingRefinement { raw in
            receivedRequests.withLock { $0.append(raw) }
        }
        let coordinator = DefaultStreamingInputCoordinator(
            editing: editing,
            transcription: transcription,
            refinement: refinement
        )

        var publishedOutputs: [String] = []
        let subscription = coordinator.refinedVoiceTextPublisher.sink { publishedOutputs.append($0) }
        defer { subscription.cancel() }

        let snapshot = "第一句。第二句"
        await coordinator.startStreaming()
        transcription.emitSnapshot(snapshot)

        // 等待单次精炼请求入队
        for _ in 0..<100 where receivedRequests.withLock({ $0.isEmpty }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(receivedRequests.withLock { $0 }, [snapshot])

        refinement.complete(snapshot, with: "第一句。第二句。")
        await coordinator.stopStreaming()
        await coordinator.waitForCleanup()

        XCTAssertEqual(receivedRequests.withLock { $0 }, [snapshot])
        XCTAssertEqual(editing.currentText, "第一句。第二句。")
        XCTAssertEqual(publishedOutputs.last, "第一句。第二句。")
    }
}

private final class PassthroughStreamingRefinementUseCase: RefinementUseCase, @unchecked Sendable {
    var state: RefinementState { .idle }
    var statePublisher: AnyPublisher<RefinementState, Never> { Just(.idle).eraseToAnyPublisher() }
    var isConfigured: Bool { true }
    func refine(customPrompt: String?) async throws {}
    func refineSelection(range: NSRange, customPrompt: String?) async throws {}
    func refineStreaming(customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func refineText(_ text: String, customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.chunk(text + "。"))
            continuation.finish()
        }
    }
    func cancel() {}
}

// Sendable: Combine 测试桥接，流 continuation 与计数均由 Mutex 保护。
private final class ControlledStreamingRefinement: RefinementUseCase, @unchecked Sendable {
    private struct State {
        var continuations: [String: AsyncThrowingStream<RefinementEvent, Error>.Continuation] = [:]
        var cancelCount = 0
        var cancelledSnapshots: Set<String> = []
        var prompts: [String: String] = [:]
    }
    private let storage = Mutex(State())
    private let onRequest: @Sendable (String) -> Void
    let isExecutingOnDevice: Bool

    init(isExecutingOnDevice: Bool = false, onRequest: @escaping @Sendable (String) -> Void) {
        self.isExecutingOnDevice = isExecutingOnDevice
        self.onRequest = onRequest
    }

    var cancelCount: Int { storage.withLock { $0.cancelCount } }
    var cancelledSnapshots: Set<String> { storage.withLock { $0.cancelledSnapshots } }
    var state: RefinementState { .idle }
    var statePublisher: AnyPublisher<RefinementState, Never> { Just(.idle).eraseToAnyPublisher() }
    var isConfigured: Bool { true }
    func refine(customPrompt: String?) async throws {}
    func refineSelection(range: NSRange, customPrompt: String?) async throws {}
    func refineStreaming(customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func refineText(_ text: String, customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<RefinementEvent, Error>.makeStream(
            bufferingPolicy: .bufferingNewest(16)
        )
        continuation.onTermination = { [weak self] termination in
            if case .cancelled = termination {
                _ = self?.storage.withLock { $0.cancelledSnapshots.insert(text) }
            }
        }
        storage.withLock { $0.continuations[text] = continuation; $0.prompts[text] = customPrompt }
        onRequest(text)
        return stream
    }
    func prompt(for snapshot: String) -> String? { storage.withLock { $0.prompts[snapshot] } }

    func send(_ text: String, for snapshot: String) {
        let continuation = storage.withLock { $0.continuations[snapshot] }
        continuation?.yield(.chunk(text))
    }
    func complete(_ snapshot: String, with text: String) {
        let continuation = storage.withLock { $0.continuations[snapshot] }
        continuation?.yield(.chunk(text))
        continuation?.finish()
    }
    func fail(_ snapshot: String) {
        let continuation = storage.withLock { $0.continuations[snapshot] }
        continuation?.finish(throwing: NSError(domain: "example", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "synthetic-error-canary"]))
    }
    func cancel() {
        let continuations = storage.withLock { s in
            s.cancelCount += 1
            return Array(s.continuations.values)
        }
        for continuation in continuations { continuation.finish() }
    }
}

// Sendable: Combine subjects and the snapshot gate are only used by this test double; the gate is Mutex-protected.
private final class GatedSnapshotTranscriptionUseCase: TranscriptionUseCase, @unchecked Sendable {
    private let gate = Mutex(false)
    private let liveSubject = CurrentValueSubject<String, Never>("")
    private let snapshotSubject = PassthroughSubject<String, Never>()

    var snapshotGateActive: Bool {
        get { gate.withLock { $0 } }
        set {
            gate.withLock { $0 = newValue }
            if !newValue { emitSnapshot("停止后的快照") }
        }
    }

    var liveTextPublisher: AnyPublisher<String, Never> {
        liveSubject.eraseToAnyPublisher()
    }

    var finalResultPublisher: AnyPublisher<TranscriptionResult, Error> {
        Empty().eraseToAnyPublisher()
    }

    var currentLanguage: Locale { Locale(identifier: "zh-Hans") }
    var supportedLanguages: [Locale] { [Locale(identifier: "zh-Hans")] }
    var snapshotPublisher: AnyPublisher<String, Never> {
        snapshotSubject.eraseToAnyPublisher()
    }

    func setLanguage(_ locale: Locale) {}
    func commitCurrentTranscription() async throws {}
    func clearLiveText() { liveSubject.send("") }

    func emitSnapshot(_ text: String) {
        snapshotSubject.send(text)
    }
}

private final class FakeTranscriptionCoordinator: TranscriptionCoordinator, @unchecked Sendable {
    let audioCaptureService: AudioCaptureService = FakeAudioCaptureService()
    let speechRecognitionService: SpeechRecognitionService = FakeSpeechRecognitionService()

    var finalResultPublisher: AnyPublisher<TranscriptionResult, Error> {
        Empty().eraseToAnyPublisher()
    }

    var liveResultPublisher: AnyPublisher<TranscriptionResult, Error> {
        Empty().eraseToAnyPublisher()
    }

    var audioLevelPublisher: AnyPublisher<Float, Never> {
        Empty().eraseToAnyPublisher()
    }

    var isTranscribing: Bool { false }

    private actor State {
        var isStartInProgress = false
        var startHasBegun = false
        var stopHasBeenObserved = false
        var stopRanDuringStart = false
        var startContinuation: CheckedContinuation<Void, Never>?
        var startBeganWaiters: [CheckedContinuation<Void, Never>] = []

        func markStartBegun() {
            startHasBegun = true
            isStartInProgress = true
            let waiters = startBeganWaiters
            startBeganWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        func waitForStartBegun() async {
            if startHasBegun { return }
            await withCheckedContinuation { continuation in
                startBeganWaiters.append(continuation)
            }
        }

        func suspendStart() async {
            await withCheckedContinuation { continuation in
                startContinuation = continuation
            }
        }

        func finishStart() {
            isStartInProgress = false
            startContinuation?.resume()
            startContinuation = nil
        }

        func markStopObserved() {
            stopHasBeenObserved = true
            if isStartInProgress {
                stopRanDuringStart = true
            }
        }

        func hasStopObserved() -> Bool {
            stopHasBeenObserved
        }
    }

    private let state = State()

    func start(language: Locale) async throws {
        await state.markStartBegun()
        await state.suspendStart()
    }

    func stop() async {
        await state.markStopObserved()
    }

    func pause() {}

    func resume() {}

    func waitUntilStartBegins() async {
        await state.waitForStartBegun()
    }

    func hasStopBeenObserved() async -> Bool {
        await state.hasStopObserved()
    }

    func finishStart() async {
        await state.finishStart()
    }

    func didStopRunDuringStart() async -> Bool {
        await state.stopRanDuringStart
    }
}

private final class FakeAudioCaptureService: AudioCaptureService, @unchecked Sendable {
    var state: AudioCaptureState = .idle

    var statePublisher: AnyPublisher<AudioCaptureState, Never> {
        Just(.idle).eraseToAnyPublisher()
    }

    var audioLevelPublisher: AnyPublisher<Float, Never> {
        Empty().eraseToAnyPublisher()
    }

    func startCapture() async throws {}

    func stopCapture() async {}

    func pauseCapture() {}

    func resumeCapture() {}

    func requestPermission() async -> Bool { true }

    var hasPermission: Bool { true }
}

private final class FakeSpeechRecognitionService: SpeechRecognitionService, @unchecked Sendable {
    var providerType: ASRProviderType { .apple }

    var resultPublisher: AnyPublisher<TranscriptionResult, Error> {
        Empty().eraseToAnyPublisher()
    }

    func startRecognition(language: Locale) async throws {}

    func stopRecognition() async {}

    func checkAvailability() async -> Bool { true }

    func requestPermission() async -> Bool { true }

    var supportedLanguages: [Locale] { [Locale(identifier: "zh-Hans")] }
}

private final class LiveResultTranscriptionCoordinator: TranscriptionCoordinator, @unchecked Sendable {
    let audioCaptureService: AudioCaptureService = FakeAudioCaptureService()
    let speechRecognitionService: SpeechRecognitionService = FakeSpeechRecognitionService()

    private let finalSubject = PassthroughSubject<TranscriptionResult, Error>()
    private let liveSubject = PassthroughSubject<TranscriptionResult, Error>()

    var finalResultPublisher: AnyPublisher<TranscriptionResult, Error> {
        finalSubject.eraseToAnyPublisher()
    }

    var liveResultPublisher: AnyPublisher<TranscriptionResult, Error> {
        liveSubject.eraseToAnyPublisher()
    }

    var audioLevelPublisher: AnyPublisher<Float, Never> {
        Empty().eraseToAnyPublisher()
    }

    var isTranscribing: Bool { false }

    func start(language: Locale) async throws {}
    func stop() async {}
    func pause() {}
    func resume() {}

    func sendLiveText(_ text: String) {
        liveSubject.send(
            TranscriptionResult(
                text: text,
                type: .partial,
                confidence: nil,
                timestamp: Date(),
                locale: Locale(identifier: "zh-Hans")
            )
        )
    }

    func sendFinalText(_ text: String) {
        finalSubject.send(TranscriptionResult(text: text, type: .final, confidence: nil,
                                              timestamp: Date(), locale: Locale(identifier: "zh-Hans")))
    }
}

private final class FakeTranscriptionLogger: LokiKit.Logger {
    private let stored = Mutex<[String]>([])
    private let level = Mutex<LogLevel>(.debug)
    var minimumLevel: LogLevel {
        get { level.withLock { $0 } }
        set { level.withLock { $0 = newValue } }
    }
    var messages: [String] { stored.withLock { $0 } }
    func log(_ level: LogLevel, _ message: @autoclosure () -> String, file: String, function: String, line: Int) {
        let value = message()
        stored.withLock { $0.append(value) }
    }
    func log(_ level: LogLevel, _ message: @autoclosure () -> String, context: [String: Any], file: String, function: String, line: Int) {
        let value = message() + String(describing: context)
        stored.withLock { $0.append(value) }
    }
}

private final class FakeEditingUseCase: EditingUseCase, @unchecked Sendable {
    private let currentTextSubject = CurrentValueSubject<String, Never>("")

    var currentText: String { currentTextSubject.value }

    var currentTextPublisher: AnyPublisher<String, Never> {
        currentTextSubject.eraseToAnyPublisher()
    }

    func applyEdit(range: CoreModels.TextRange, newText: String) throws {}
    func replaceAll(with text: String) throws { currentTextSubject.send(text) }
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

private class NamedTranscriptionCoordinator: TranscriptionCoordinator, @unchecked Sendable {
    let audioCaptureService: AudioCaptureService = FakeAudioCaptureService()
    let speechRecognitionService: SpeechRecognitionService = FakeSpeechRecognitionService()

    private actor State {
        var events: [String] = []
        func append(_ event: String) { events.append(event) }
        func snapshot() -> [String] { events }
    }

    private let state = State()
    private let name: String

    init(name: String) {
        self.name = name
    }

    var finalResultPublisher: AnyPublisher<TranscriptionResult, Error> {
        Empty().eraseToAnyPublisher()
    }

    var liveResultPublisher: AnyPublisher<TranscriptionResult, Error> {
        Empty().eraseToAnyPublisher()
    }

    var audioLevelPublisher: AnyPublisher<Float, Never> {
        Empty().eraseToAnyPublisher()
    }

    var isTranscribing: Bool { false }

    func start(language: Locale) async throws {
        await state.append("start:\(language.identifier)")
    }

    func stop() async {
        await state.append("stop")
    }

    func pause() {
        Task { await state.append("pause") }
    }

    func resume() {
        Task { await state.append("resume") }
    }

    func events() async -> [String] {
        await state.snapshot()
    }
}

private final class ModelLoadingTranscriptionCoordinator: NamedTranscriptionCoordinator, ModelLoadingObservable, @unchecked Sendable {
    private let loadingSubject: CurrentValueSubject<ModelLoadingState, Never>

    init(state: ModelLoadingState) {
        self.loadingSubject = CurrentValueSubject(state)
        super.init(name: "primary")
    }

    var modelLoadingState: ModelLoadingState {
        loadingSubject.value
    }

    var modelLoadingStatePublisher: AnyPublisher<ModelLoadingState, Never> {
        loadingSubject.eraseToAnyPublisher()
    }
}

private final class DeferredModelLoadingTranscriptionCoordinator:
    NamedTranscriptionCoordinator,
    ModelLoadingObservable,
    ModelLoadingStartControlling,
    @unchecked Sendable {
    private let loadingSubject: CurrentValueSubject<ModelLoadingState, Never>

    init(state: ModelLoadingState) {
        self.loadingSubject = CurrentValueSubject(state)
        super.init(name: "deferred")
    }

    var modelLoadingState: ModelLoadingState {
        loadingSubject.value
    }

    var modelLoadingStatePublisher: AnyPublisher<ModelLoadingState, Never> {
        loadingSubject.eraseToAnyPublisher()
    }

    var blocksRecordingUntilModelReady: Bool {
        false
    }
}
