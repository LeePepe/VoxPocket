#if os(macOS)
import XCTest
import Synchronization
import PlatformAdapters
import Persistence
import Preferences
@testable import UseCases

@MainActor
final class PostPasteEditObservationUseCaseTests: XCTestCase {
    func testInSpanUTF16ReplacementPromotesAfterTwoOccurrences() async throws {
        try await withFixture { fixture in
            for occurrence in 1...2 {
                let token = fixture.start()
                await fixture.emit(snapshot(prefix: "😀", selected: "alpha", location: 2, length: 5), through: token)
                await fixture.emit(snapshot(prefix: "😀beta", location: 6), through: token)
                let settleWait = await fixture.nextSettleWait()
                settleWait?.gate.finish()
                await token.waitForCancellation()
                let entries = await fixture.store.entries()
                XCTAssertEqual(entries.map(\.occurrences), [occurrence])
                let matches = await fixture.dictionary.topMatches(in: "alpha")
                XCTAssertEqual(matches.map(\.replacement), occurrence == 2 ? ["beta"] : [])
            }
        }
    }

    func testMultiKeystrokeReplacementWaitsToSettleBeforeRecording() async throws {
        try await withFixture { fixture in
            let token = fixture.start()
            await fixture.emit(snapshot(prefix: "😀", selected: "alpha", location: 2, length: 5), through: token)
            for replacement in ["b", "be", "bet", "beta"] {
                await fixture.emit(snapshot(prefix: "😀\(replacement)", location: 2 + replacement.utf16.count), through: token)
                let settleWait = await fixture.nextSettleWait()
                let entries = await fixture.store.entries()
                XCTAssertTrue(entries.isEmpty)
                if replacement == "beta" { settleWait?.gate.finish() }
            }
            await token.waitForCancellation()
            let entries = await fixture.store.entries()
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.map(\.source), ["alpha"])
            XCTAssertEqual(entries.map(\.replacement), ["beta"])
            XCTAssertEqual(entries.map(\.occurrences), [1])
        }
    }

    func testOutOfSpanEditIsIgnoredUntilDeadline() async throws {
        try await withFixture { fixture in
            let token = fixture.start()
            await fixture.emit(snapshot(prefix: "😀alpha ", selected: "other", location: 8, length: 5), through: token)
            await fixture.emit(snapshot(prefix: "😀alpha changed", location: 15), through: token)
            await fixture.expire(token)
            let entries = await fixture.store.entries()
            XCTAssertTrue(entries.isEmpty)
        }
    }

    func testWrongAppWrongElementAndSecureFieldStopObservation() async throws {
        for invalid in [snapshot(app: "example-other"), snapshot(element: "other"), nil] {
            try await withFixture { fixture in
                let token = fixture.start()
                await fixture.emit(snapshot(prefix: "😀", selected: "alpha", location: 2, length: 5), through: token)
                await fixture.emit(invalid, through: token)
                await token.waitForCancellation()
                let entries = await fixture.store.entries()
                XCTAssertTrue(entries.isEmpty)
            }
        }
    }

    func testSecondObservationCancelsPreviousToken() async throws {
        try await withFixture { fixture in
            let first = fixture.start()
            await fixture.emit(snapshot(), through: first)
            let second = fixture.start()
            await first.waitForCancellation()
            XCTAssertFalse(second.isCancelled)
            await fixture.emit(nil, through: second)
            await second.waitForCancellation()
        }
    }

    func testFifteenSecondDeadlineCancelsObserverToken() async throws {
        try await withFixture { fixture in
            let token = fixture.start()
            XCTAssertFalse(token.isCancelled)
            await fixture.expire(token)
        }
    }

    private func withFixture(_ run: @MainActor (Fixture) async -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "PostPasteEditObservationUseCaseTests.\(UUID())"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        guard let defaults = UserDefaults(suiteName: suite) else {
            XCTFail("Could not create isolated preferences")
            return
        }
        let preferences = UserDefaultsPreferencesStore(defaults: defaults)
        await run(Fixture(fileURL: directory.appendingPathComponent("dictionary.json"), preferences: preferences))
    }
}

private func snapshot(app: String = "example-editor", element: String = "editor", prefix: String = "",
                      selected: String = "", location: Int = 0, length: Int = 0) -> FocusedContextSnapshot {
    .init(application: .init(bundleID: app, appName: "Example"), elementIdentifier: element,
          prefix: prefix, selected: selected, suffix: "", selectionRange: NSRange(location: location, length: length))
}

@MainActor
private final class Fixture {
    let store: VoiceDictionaryStore
    let dictionary: DefaultVoiceDictionaryUseCase
    let accessibility = FakeAccessibility()
    let backend = FakeBackend()
    let scheduler = ManualScheduler()
    let useCase: DefaultPostPasteEditObservationUseCase

    init(fileURL: URL, preferences: UserDefaultsPreferencesStore) {
        store = VoiceDictionaryStore(fileURL: fileURL)
        dictionary = DefaultVoiceDictionaryUseCase(store: store, preferences: preferences)
        useCase = DefaultPostPasteEditObservationUseCase(accessibility: accessibility, dictionary: dictionary,
                                                         backend: backend, scheduler: scheduler)
    }

    func start() -> FakeToken {
        useCase.start(pastedText: "😀alpha", replacing: snapshot())
        return backend.tokens.last!
    }

    func emit(_ value: FocusedContextSnapshot?, through token: FakeToken) async {
        await accessibility.setSnapshot(value)
        var reads = accessibility.reads.stream.makeAsyncIterator()
        token.onEvent()
        _ = await reads.next()
    }

    func nextSettleWait() async -> ManualScheduler.Wait? {
        var waits = scheduler.settleWaits.stream.makeAsyncIterator()
        let wait = await waits.next()
        XCTAssertEqual(wait?.duration, .milliseconds(750))
        return wait
    }

    func expire(_ token: FakeToken) async {
        var waits = scheduler.waits.stream.makeAsyncIterator()
        let wait = await waits.next()
        XCTAssertEqual(wait?.duration, .seconds(15))
        wait?.gate.finish()
        await token.waitForCancellation()
    }
}

private actor FakeAccessibility: AccessibilityService {
    nonisolated let reads = AsyncStream<Void>.makeStream()
    nonisolated var permissionStatus: AccessibilityPermissionStatus { .authorized }
    nonisolated func checkPermission() -> Bool { true }
    func requestPermission() async -> Bool { true }
    func insertTextToFocusedElement(_ text: String) async throws {}
    func getTextFromFocusedElement() async throws -> String? { nil }
    func getSelectedTextFromFocusedElement() async throws -> String? { nil }
    func replaceSelectedTextInFocusedElement(_ text: String) async throws {}
    private var value: FocusedContextSnapshot?
    func setSnapshot(_ value: FocusedContextSnapshot?) { self.value = value }
    func focusedContextSnapshot(matching target: FocusedContextSnapshot) async -> FocusedContextSnapshot? {
        let snapshot = value
        reads.continuation.yield(())
        return snapshot
    }
}

private final class FakeBackend: AccessibilityObserverBackend {
    private let storedTokens = Mutex<[FakeToken]>([])
    var tokens: [FakeToken] { storedTokens.withLock { $0 } }
    func start(for target: FocusedContextSnapshot, onEvent: @escaping @Sendable () -> Void) -> any AccessibilityObserverToken {
        let token = FakeToken(onEvent: onEvent)
        storedTokens.withLock { $0.append(token) }
        return token
    }
}

private final class FakeToken: AccessibilityObserverToken {
    let onEvent: @Sendable () -> Void
    private let cancellations = AsyncStream<Void>.makeStream()
    private let cancelled = Mutex(false)
    var isCancelled: Bool { cancelled.withLock { $0 } }

    init(onEvent: @escaping @Sendable () -> Void) { self.onEvent = onEvent }
    func cancel() {
        cancelled.withLock { $0 = true }
        cancellations.continuation.finish()
    }
    func waitForCancellation() async {
        for await _ in cancellations.stream {}
    }
}

private struct ManualScheduler: AccessibilityObservationScheduler {
    struct Wait: Sendable {
        let duration: Duration
        let gate: AsyncStream<Void>.Continuation
    }
    let waits = AsyncStream<Wait>.makeStream()
    let settleWaits = AsyncStream<Wait>.makeStream()

    func sleep(for duration: Duration) async throws {
        let deadline = AsyncStream<Void>.makeStream()
        let stream = duration == .seconds(15) ? waits : settleWaits
        stream.continuation.yield(Wait(duration: duration, gate: deadline.continuation))
        var iterator = deadline.stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }
}
#endif
