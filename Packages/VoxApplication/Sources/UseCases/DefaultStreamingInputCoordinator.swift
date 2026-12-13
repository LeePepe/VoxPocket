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

    private enum Phase: Equatable {
        case idle, streaming(UUID), stopping(UUID)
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
        var reconciler = StreamingTextReconciler()
    }

    private let state = Mutex(State())
    private let refinedVoiceTextSubject = PassthroughSubject<String, Never>()

    public var refinedVoiceTextPublisher: AnyPublisher<String, Never> {
        refinedVoiceTextSubject.eraseToAnyPublisher()
    }

    public init(
        editing: EditingUseCase,
        transcription: TranscriptionUseCase,
        refinement: RefinementUseCase,
        logger: Logger? = nil,
        stopTimeout: Duration = .seconds(5),
        dictionaryUseCase: (any VoiceDictionaryUseCase)? = nil
    ) {
        editingUseCase = editing
        transcriptionUseCase = transcription
        refinementUseCase = refinement
        self.logger = logger ?? PrintLogger(subsystem: "StreamingInputCoordinator")
        self.stopTimeout = stopTimeout
        self.dictionaryUseCase = dictionaryUseCase
    }

    public func startStreaming() async {
        let id = UUID()
        guard state.withLock({ s in
            guard s.phase == .idle else { return false }
            s.phase = .streaming(id)
            return true
        }) else { return }
        editingUseCase.setVoiceAnchor(editingUseCase.currentText.utf16.count)
        editingUseCase.setVoiceZoneLocked(true)
        let subscription = transcriptionUseCase.snapshotPublisher.sink { [weak self] snapshot in
            self?.schedule(snapshot, session: id)
        }
        guard state.withLock({ s in
            guard s.phase == .streaming(id) else { return false }
            s.subscription = subscription
            return true
        }) else {
            subscription.cancel()
            return
        }
        transcriptionUseCase.snapshotGateActive = true
        if state.withLock({ $0.phase == .stopping(id) || $0.phase == .idle }) {
            transcriptionUseCase.snapshotGateActive = false
        }
    }

    public func stopStreaming() async {
        guard let (id, subscription, work) = state.withLock({ s -> (UUID, AnyCancellable?, Work?)? in
            guard case .streaming(let id) = s.phase else { return nil }
            s.phase = .stopping(id)
            defer { s.subscription = nil }
            return (id, s.subscription, s.work)
        }) else { return }
        transcriptionUseCase.snapshotGateActive = false
        subscription?.cancel()
        defer { finish(session: id) }

        var finished = true
        if let work { finished = await waitForRefinement(work.completion) }
        guard let candidate = state.withLock({ s -> String? in
            guard s.phase == .stopping(id) else { return nil }
            s.generation += 1
            s.work = nil
            guard finished, let result = s.result else { return s.snapshot }
            return s.reconciler.finalize(snapshot: s.snapshot, refined: result)
        }) else { return }
        if !finished {
            work?.cancel()
            refinementUseCase.cancel()
        }
        guard !candidate.isEmpty, !Task.isCancelled else { return }
        let output = await dictionaryUseCase?.applyLocally(to: candidate) ?? candidate
        await MainActor.run {
            guard self.state.withLock({ $0.phase == .stopping(id) }), !Task.isCancelled else { return }
            if !self.voiceZoneReflects(output) { try? self.editingUseCase.replaceVoiceZone(with: output) }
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
            defer { s.subscription = nil; s.work = nil }
            return (s.subscription, s.work)
        }) else { return }
        transcriptionUseCase.snapshotGateActive = false
        subscription?.cancel()
        work?.cancel()
        refinementUseCase.cancel()
        finish(session: id)
    }

    private func finish(session id: UUID) {
        guard state.withLock({ $0.phase == .stopping(id) }) else { return }
        editingUseCase.setVoiceZoneLocked(false)
        editingUseCase.clearVoiceAnchor()
        state.withLock { s in
            guard s.phase == .stopping(id) else { return }
            s = State(generation: s.generation)
        }
    }

    private func schedule(_ snapshot: String, session id: UUID) {
        let (completion, signal) = AsyncStream<Void>.makeStream()
        let (start, trigger) = AsyncStream<Void>.makeStream()
        guard let previous = state.withLock({ s -> Work?? in
            guard s.phase == .streaming(id) else { return nil }
            let old = s.work
            s.snapshot = snapshot
            s.result = nil
            s.generation += 1
            let generation = s.generation
            let task = Task { [weak self] in
                defer { signal.finish() }
                for await _ in start {
                    await self?.refine(snapshot, generation: generation)
                }
            }
            s.work = Work(task: task, completion: completion, signal: signal)
            return .some(old)
        }) else { return }
        previous?.cancel()
        refinementUseCase.cancel()
        trigger.yield(())
        trigger.finish()
    }

    private func refine(_ snapshot: String, generation: UInt64) async {
        guard isCurrent(generation) else { return }
        do {
            var result = ""
            for try await event in refinementUseCase.refineText(snapshot, customPrompt: nil) {
                guard isCurrent(generation) else { return }
                if case .chunk(let text) = event {
                    result = text
                    guard let rendered = state.withLock({ s -> String? in
                        guard s.generation == generation else { return nil }
                        return s.reconciler.reduce(snapshot: snapshot, refined: text)
                    }) else { return }
                    await publish(rendered, generation: generation)
                }
            }
            state.withLock { s in
                guard s.generation == generation else { return }
                s.result = result.isEmpty ? nil : result
            }
        } catch {
            guard isCurrent(generation) else { return }
            logger.error("refinement_stream_failed")
            await publish(snapshot, generation: generation)
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        !Task.isCancelled && state.withLock { $0.generation == generation }
    }

    @MainActor
    private func publish(_ text: String, generation: UInt64) async {
        let output = await dictionaryUseCase?.applyLocally(to: text) ?? text
        guard isCurrent(generation) else { return }
        try? editingUseCase.replaceVoiceZone(with: output)
        guard isCurrent(generation) else { return }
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
}
