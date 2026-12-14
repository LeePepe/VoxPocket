import Foundation
import Combine
import Synchronization
import VoxCore
@testable import UseCases

final class NonCooperativeStreamingRefinement: RefinementUseCase, @unchecked Sendable {
    private struct State {
        var continuation: AsyncThrowingStream<RefinementEvent, Error>.Continuation?
        var cancelCount = 0
    }

    private let storage = Mutex(State())
    private let onRequest: @Sendable () -> Void

    init(onRequest: @escaping @Sendable () -> Void) {
        self.onRequest = onRequest
    }

    var cancelCount: Int { storage.withLock { $0.cancelCount } }
    var state: RefinementState { .refining(progress: "synthetic") }
    var statePublisher: AnyPublisher<RefinementState, Never> { Just(state).eraseToAnyPublisher() }
    var isConfigured: Bool { true }

    func refine(customPrompt: String?) async throws {}
    func refineSelection(range: NSRange, customPrompt: String?) async throws {}
    func refineStreaming(customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func refineText(_ text: String, customPrompt: String?) -> AsyncThrowingStream<RefinementEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<RefinementEvent, Error>.makeStream()
        storage.withLock { $0.continuation = continuation }
        onRequest()
        return stream
    }

    func cancel() {
        storage.withLock { $0.cancelCount += 1 }
    }

    func finish(_ text: String) {
        let continuation = storage.withLock { $0.continuation }
        continuation?.yield(.chunk(text))
        continuation?.finish()
    }
}
