import Foundation
import Testing
@testable import VoxPocket
#if !SWIFT_PACKAGE
import CoreModels
import UseCases
#endif

@MainActor
struct AppPersistenceStartupTests {
    @Test func backgroundAndSaveShareOnePreparation() async {
        let startup = AppPersistenceStartup()
        let loader = FakePersistenceLoader()
        let background = Task { await startup.prepare(loader.load) }
        await loader.waitUntilStarted()
        let save = Task { await startup.prepare(loader.load) }
        loader.finish()
        #expect(await background.value)
        #expect(await save.value)
        #expect(await startup.prepare(loader.load))
        #expect(loader.calls == 1)
    }

    @Test func cancelledCallerDoesNotCancelStorePreparation() async {
        let startup = AppPersistenceStartup()
        let loader = FakePersistenceLoader()
        let caller = Task { await startup.prepare(loader.load) }
        await loader.waitUntilStarted()
        caller.cancel()
        let save = Task { await startup.prepare(loader.load) }
        loader.finish()
        #expect(await save.value)
        #expect(loader.calls == 1)
        #expect(!loader.wasCancelled)
    }

    @Test func failureSharesInFlightAttemptAndAllowsSubsequentRetryToRecover() async {
        let startup = AppPersistenceStartup()
        let loader = FakePersistenceLoader()
        loader.shouldFail = true
        let first = Task { await startup.prepare(loader.load) }
        await loader.waitUntilStarted()
        let concurrent = Task { await startup.prepare(loader.load) }
        loader.finish()
        #expect(await first.value == false)
        #expect(await concurrent.value == false)
        #expect(loader.calls == 1)

        var retrySucceeded = false
        #expect(await startup.prepare { retrySucceeded = true } == true)
        #expect(retrySucceeded)
        // Once ready, subsequent prepare calls remain cached and do not re-open the store.
        var extraCalls = 0
        #expect(await startup.prepare { extraCalls += 1 } == true)
        #expect(extraCalls == 0)
    }

    @Test func preparationWorksWithoutAnyWindow() async {
        let startup = AppPersistenceStartup()
        var prepared = false
        #expect(await startup.prepare { prepared = true })
        #expect(prepared)
    }

    @Test func proxySessionUseCaseMigratesInMemorySessionsWhenSwitchingBacking() async throws {
        let inMemory = InMemorySessionUseCase()
        let persistent = InMemorySessionUseCase()
        let proxy = ProxySessionUseCase(backing: inMemory)

        _ = try await proxy.saveCompletedSession(
            title: "First Second Session",
            rawText: "raw transcript before swiftdata",
            refinedText: "refined transcript before swiftdata"
        )
        _ = try await proxy.createSession(title: "Active Draft Session")

        await proxy.switchBacking(to: persistent)

        let migrated = try await proxy.fetchAllSessions()
        #expect(migrated.count == 2)
        let hasCompletedSession = migrated.contains { session in
            session.title == "First Second Session"
                && session.rawText == "raw transcript before swiftdata"
                && session.refinedText == "refined transcript before swiftdata"
        }
        let hasDraftSession = migrated.contains { session in
            session.title == "Active Draft Session"
        }
        #expect(hasCompletedSession)
        #expect(hasDraftSession)
    }
}

private enum FakePersistenceError: Error { case unavailable }

@MainActor
private final class FakePersistenceLoader {
    var calls = 0
    var wasCancelled = false
    var shouldFail = false
    private var completion: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func load() async throws {
        calls += 1
        await withCheckedContinuation { continuation in
            completion = continuation
            started?.resume()
            started = nil
        }
        wasCancelled = Task.isCancelled
        if shouldFail {
            throw FakePersistenceError.unavailable
        }
    }

    func waitUntilStarted() async {
        guard completion == nil else { return }
        await withCheckedContinuation { started = $0 }
    }

    func finish() {
        completion?.resume()
        completion = nil
    }
}
