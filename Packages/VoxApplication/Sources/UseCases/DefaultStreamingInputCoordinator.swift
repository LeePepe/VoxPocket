import Foundation
import Combine
import Synchronization
import LokiKit

// Sendable: Combine bridge. State transitions are serialized by Mutex; publication is on MainActor.
// SAFETY: Subscription ownership is transferred out of state before cancellation.
public final class DefaultStreamingInputCoordinator: StreamingInputCoordinator, @unchecked Sendable {
    private let editingUseCase: EditingUseCase
    private let transcriptionUseCase: TranscriptionUseCase
    private let refinementUseCase: RefinementUseCase
    private let logger: Logger
    private let stopTimeout: Duration
    private let dictionaryUseCase: (any VoiceDictionaryUseCase)?
    private let autoRefinementGate: AutoRefinementGate

    private enum Phase: Equatable {
        case idle, starting(UUID), streaming(UUID), stopping(UUID)
    }

    private struct Work: Sendable {
        let task: Task<Void, Never>
        let completion: AsyncStream<Void>
        let signal: AsyncStream<Void>.Continuation

        func cancel() {
            task.cancel()
            signal.finish()
        }
    }

    // Sendable: AnyCancellable is owned exclusively by the mutex or its cancellation caller.
    // SAFETY: No callback or cancellation runs under the mutex.
    private struct State: @unchecked Sendable {
        var phase: Phase = .idle
        var generation: UInt64 = 0
        var subscription: AnyCancellable?
        var work: Work?
        var snapshot = ""
        var result: String?
        /// 最近一次经 `publish` 完成本地词典修正并已推送到 `refinedVoiceTextSubject` 的源文本与产出文本；
        /// 若 `stopStreaming()` 结算的最终 candidate 与此一致且 voiceZone 已同步，则直接复用，跳过重复 `applyLocally` 与主线程重绘。
        var lastPublishedSource: String?
        var lastPublishedOutput: String?
        var windows = StreamingRefinementWindows()
        /// 当前会话已完成的窗口精炼耗时累计（毫秒）；跳过或失败时不计入。
        var sessionRefinementDurationMs: Int?
        /// 最近一次 `stopStreaming()` 结算出的 LLM 精炼耗时（毫秒），供上层耗时记录读取。
        var lastRefinementDurationMs: Int?
    }

    private let state = Mutex(State())
    private let editorTransitionLock = Mutex<Void>(())
    private let workers = Mutex<[UUID: Task<Void, Never>]>([:])
    private let refinedVoiceTextSubject = PassthroughSubject<String, Never>()

    public var refinedVoiceTextPublisher: AnyPublisher<String, Never> {
        refinedVoiceTextSubject.eraseToAnyPublisher()
    }

    public var lastRefinementDurationMs: Int? {
        state.withLock { $0.lastRefinementDurationMs }
    }

    public init(
        editing: EditingUseCase,
        transcription: TranscriptionUseCase,
        refinement: RefinementUseCase,
        logger: Logger? = nil,
        stopTimeout: Duration = .seconds(5),
        dictionaryUseCase: (any VoiceDictionaryUseCase)? = nil,
        autoRefinementGate: AutoRefinementGate = AutoRefinementGate(enabled: true)
    ) {
        editingUseCase = editing
        transcriptionUseCase = transcription
        refinementUseCase = refinement
        self.logger = logger ?? PrintLogger(subsystem: "StreamingInputCoordinator")
        self.stopTimeout = stopTimeout
        self.dictionaryUseCase = dictionaryUseCase
        self.autoRefinementGate = autoRefinementGate
    }

    public func startStreaming() async {
        let id = UUID()
        guard state.withLock({ s in
            guard s.phase == .idle else { return false }
            s.phase = .starting(id)
            s.sessionRefinementDurationMs = nil
            s.lastRefinementDurationMs = nil
            return true
        }) else { return }
        let subscription = transcriptionUseCase.snapshotPublisher.sink { [weak self] snapshot in
            self?.schedule(snapshot, session: id)
        }
        let started = editorTransitionLock.withLock { _ -> Bool in
            guard state.withLock({ $0.phase == .starting(id) }) else { return false }
            editingUseCase.setVoiceAnchor(editingUseCase.currentText.utf16.count)
            editingUseCase.setVoiceZoneLocked(true)
            let committed = state.withLock { s -> Bool in
                guard s.phase == .starting(id) else { return false }
                s.subscription = subscription
                s.phase = .streaming(id)
                return true
            }
            if !committed {
                editingUseCase.setVoiceZoneLocked(false)
                editingUseCase.clearVoiceAnchor()
                return false
            }
            transcriptionUseCase.snapshotGateActive = true
            return true
        }
        if !started {
            subscription.cancel()
            return
        }
    }

    public func stopStreaming() async {
        guard let (id, subscription, work) = state.withLock({ s -> (UUID, AnyCancellable?, Work?)? in
            switch s.phase {
            case .starting(let id), .streaming(let id):
                s.phase = .stopping(id)
                defer { s.subscription = nil }
                return (id, s.subscription, s.work)
            case .idle, .stopping:
                return nil
            }
        }) else { return }
        editorTransitionLock.withLock { _ in
            if state.withLock({ $0.phase == .stopping(id) }) {
                transcriptionUseCase.snapshotGateActive = false
            }
        }
        subscription?.cancel()
        defer { finish(session: id) }

        var finished = true
        if let work { finished = await waitForRefinement(work.completion) }
        guard let (candidate, reusedOutput) = state.withLock({ s -> (String, String?)? in
            guard s.phase == .stopping(id) else { return nil }
            s.generation += 1
            s.work = nil
            s.lastRefinementDurationMs = finished ? s.sessionRefinementDurationMs : nil
            let candidate = finished ? (s.result ?? s.snapshot) : s.snapshot
            let reused = (s.lastPublishedSource == candidate) ? s.lastPublishedOutput : nil
            return (candidate, reused)
        }) else { return }
        if !finished {
            work?.cancel()
            refinementUseCase.cancel()
        }
        guard !candidate.isEmpty, !Task.isCancelled else { return }
        if let reusedOutput {
            let alreadySynced = editorTransitionLock.withLock { _ -> Bool in
                guard state.withLock({ $0.phase == .stopping(id) }), !Task.isCancelled else { return true }
                return voiceZoneReflects(reusedOutput)
            }
            if alreadySynced { return }
        }
        let output: String
        if let reusedOutput {
            output = reusedOutput
        } else {
            output = await dictionaryUseCase?.applyLocally(to: candidate) ?? candidate
        }
        await MainActor.run {
            let applied = self.editorTransitionLock.withLock { _ -> Bool in
                guard self.state.withLock({ $0.phase == .stopping(id) }), !Task.isCancelled else { return false }
                if !self.voiceZoneReflects(output) { try? self.editingUseCase.replaceVoiceZone(with: output) }
                return true
            }
            guard applied else { return }
            self.refinedVoiceTextSubject.send(output)
        }
    }

    public func cancel() {
        let id = UUID()
        guard let (subscription, work) = state.withLock({ s -> (AnyCancellable?, Work?)? in
            guard s.phase != .idle else { return nil }
            // Revoke a pending stop's ownership before waking its waiter.
            s.phase = .stopping(id)
            s.generation += 1
            s.sessionRefinementDurationMs = nil
            s.lastRefinementDurationMs = nil
            defer { s.subscription = nil; s.work = nil }
            return (s.subscription, s.work)
        }) else { return }
        editorTransitionLock.withLock { _ in
            if state.withLock({ $0.phase == .stopping(id) }) {
                transcriptionUseCase.snapshotGateActive = false
            }
        }
        subscription?.cancel()
        work?.cancel()
        refinementUseCase.cancel()
        finish(session: id)
    }

    private func finish(session id: UUID) {
        editorTransitionLock.withLock { _ in
            guard state.withLock({ $0.phase == .stopping(id) }) else { return }
            editingUseCase.setVoiceZoneLocked(false)
            editingUseCase.clearVoiceAnchor()
            transcriptionUseCase.snapshotGateActive = false
            state.withLock { s in
                guard s.phase == .stopping(id) else { return }
                let lastDuration = s.lastRefinementDurationMs
                s = State(generation: s.generation, lastRefinementDurationMs: lastDuration)
            }
        }
    }

    public func waitForCleanup() async {
        for task in workers.withLock({ Array($0.values) }) { await task.value }
    }

    private func schedule(_ snapshot: String, session id: UUID) {
        let workerID = UUID()
        let (completion, signal) = AsyncStream<Void>.makeStream()
        let (start, trigger) = AsyncStream<Void>.makeStream()
        guard let previous = state.withLock({ s -> Work?? in
            guard s.phase == .streaming(id) else { return nil }
            let old = s.work
            s.snapshot = snapshot
            s.windows.begin(snapshot, at: .now)
            s.result = nil
            s.lastPublishedSource = nil
            s.lastPublishedOutput = nil
            s.generation += 1
            let generation = s.generation
            let task = Task { [weak self] in
                defer {
                    self?.workers.withLock { $0[workerID] = nil }
                    signal.finish()
                }
                for await _ in start {
                    await self?.refine(snapshot, generation: generation)
                }
            }
            workers.withLock { $0[workerID] = task }
            s.work = Work(task: task, completion: completion, signal: signal)
            return .some(old)
        }) else { return }
        previous?.cancel()
        refinementUseCase.cancel()
        trigger.yield(())
        trigger.finish()
    }

    private func refine(_ snapshot: String, generation: UInt64) async {
        if !autoRefinementGate.isEnabled {
            guard isCurrent(generation) else { return }
            state.withLock { s in
                if s.generation == generation { s.result = snapshot }
            }
            await publish(snapshot, generation: generation)
            return
        }
        guard var windows = state.withLock({ $0.generation == generation ? $0.windows : nil }) else { return }
        var lastPublished: String?
        do {
            while isCurrent(generation), let window = windows.next(in: snapshot) {
                let windowStart = ContinuousClock.now
                let result = try await refine(window, windows: windows, generation: generation)
                guard isCurrent(generation) else { return }
                let elapsedMs = Self.durationMilliseconds(windowStart.duration(to: .now))
                lastPublished = result.partial
                windows.complete(window, refined: result.text)
                state.withLock { s in
                    if s.generation == generation {
                        s.windows = windows
                        s.sessionRefinementDurationMs = (s.sessionRefinementDurationMs ?? 0) + elapsedMs
                    }
                }
                if !window.freezes { break }
            }
            guard isCurrent(generation) else { return }
            let result = windows.result(for: snapshot)
            state.withLock { s in
                if s.generation == generation { s.result = result }
            }
            if result != lastPublished { await publish(result, generation: generation) }
        } catch {
            guard isCurrent(generation) else { return }
            logger.error("refinement_stream_failed")
            await publish(snapshot, generation: generation)
        }
    }

    private func refine(
        _ window: StreamingRefinementWindows.Window, windows: StreamingRefinementWindows, generation: UInt64
    ) async throws -> (text: String, partial: String?) {
        var text = ""
        var partial: String?
        let prompt = RefinementPromptContextPolicy.streamingWindowPrompt(
            isOnDevice: refinementUseCase.isExecutingOnDevice,
            precedingContext: window.context
        )
        for try await event in refinementUseCase.refineText(window.raw, customPrompt: prompt) {
            guard isCurrent(generation) else { throw CancellationError() }
            if case .chunk(let chunk) = event, !chunk.isEmpty {
                text = chunk
                let rendered = windows.renderPartial(chunk, in: window)
                partial = rendered
                await publish(rendered, generation: generation)
            }
        }
        return (text, partial)
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        !Task.isCancelled && state.withLock { $0.generation == generation }
    }

    @MainActor
    private func publish(_ text: String, generation: UInt64) async {
        let output = await dictionaryUseCase?.applyLocally(to: text) ?? text
        let applied = editorTransitionLock.withLock { _ -> Bool in
            guard isCurrent(generation) else { return false }
            try? editingUseCase.replaceVoiceZone(with: output)
            let stillCurrent = isCurrent(generation)
            if stillCurrent {
                state.withLock { s in
                    if s.generation == generation {
                        s.lastPublishedSource = text
                        s.lastPublishedOutput = output
                    }
                }
            }
            return stillCurrent
        }
        guard applied else { return }
        refinedVoiceTextSubject.send(output)
    }

    private func waitForRefinement(_ completion: AsyncStream<Void>) async -> Bool {
        let (race, signal) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let waiter = Task {
            var iterator = completion.makeAsyncIterator()
            _ = await iterator.next()
            signal.yield(true)
        }
        let timeout = Task { [stopTimeout] in
            try await Task.sleep(for: stopTimeout)
            signal.yield(false)
        }
        defer { waiter.cancel(); timeout.cancel(); signal.finish() }
        var iterator = race.makeAsyncIterator()
        return await iterator.next() ?? false
    }

    private func voiceZoneReflects(_ text: String) -> Bool {
        guard let anchor = editingUseCase.voiceAnchorLocation else { return false }
        let currentText = editingUseCase.currentText as NSString
        return currentText.substring(from: min(anchor, currentText.length)) == text
    }

    private static func durationMilliseconds(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        let ms = Double(seconds) * 1000.0 + Double(attoseconds) / 1e15
        return max(0, Int(ms.rounded()))
    }
}
