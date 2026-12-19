import XCTest
import CoreModels
import KeyboardIPC
import Synchronization
@testable import UseCases

@MainActor
final class KeyboardBridgeUseCaseTests: XCTestCase {
    private func makeTempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxpocket-keyboard-usecase-tests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testCommandLifecyclePingStartStopCancelAndAck() async throws {
        let store = KeyboardIPCStore(directoryURL: makeTempDirectory())
        let signal = InMemoryKeyboardSignal()
        let warmManager = FakeKeyboardWarmAudioManager()

        var isRecording = false
        var activeCaptureID = UUID()
        var events: [String] = []
        let fixedNow = Date(timeIntervalSince1970: 1_760_100_000)

        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: {
                    guard !isRecording else { return nil }
                    isRecording = true
                    activeCaptureID = UUID()
                    events.append("start")
                    return activeCaptureID
                },
                stopCapture: {
                    isRecording = false
                    events.append("stop")
                },
                cancelCapture: {
                    isRecording = false
                    events.append("cancel")
                },
                isRecording: { isRecording }
            ),
            idleTimeoutSeconds: 600,
            heartbeatIntervalSeconds: 60,
            nowProvider: { fixedNow }
        )

        useCase.start()
        await useCase.flushPendingPersistence()

        // 1. Ping refreshes host heartbeat
        let wrotePing = await store.enqueueCommand(KeyboardBridgeCommand(kind: .ping, sentAt: fixedNow))
        XCTAssertTrue(wrotePing)
        await useCase.processIncomingCommandFromStore()
        let afterPingOpt = await store.readSnapshot()
        let afterPing = try XCTUnwrap(afterPingOpt)
        XCTAssertEqual(afterPing.hostHeartbeatAt, fixedNow)
        let remainingPing = await store.readPendingCommands()
        XCTAssertTrue(remainingPing.isEmpty)

        // 2. StartRecording activates warm audio session and starts an identified .text capture
        let startCmd = KeyboardBridgeCommand(kind: .startRecording, sentAt: fixedNow.addingTimeInterval(1))
        let wroteStart = await store.enqueueCommand(startCmd)
        XCTAssertTrue(wroteStart)
        await useCase.processIncomingCommandFromStore()
        XCTAssertEqual(events, ["start"])
        XCTAssertTrue(warmManager.isWarmActive)
        XCTAssertTrue(useCase.isWarmSessionActive)

        // Duplicate command ID must be ignored idempotently
        await useCase.handleCommand(startCmd)
        XCTAssertEqual(events, ["start"])

        // 3. State sync moves through listening -> transcribing -> refining -> readyToInsert
        useCase.syncCaptureState(.recording(mode: .text), captureID: activeCaptureID, livePreview: "正在说的话")
        await useCase.flushPendingPersistence()
        let listeningSnap = await store.readSnapshot()
        XCTAssertEqual(listeningSnap?.phase, .listening)
        XCTAssertEqual(listeningSnap?.previewText, "正在说的话")

        useCase.syncCaptureState(.transcribing, captureID: activeCaptureID, livePreview: "正在说的话")
        await useCase.flushPendingPersistence()
        let transcribingSnap = await store.readSnapshot()
        XCTAssertEqual(transcribingSnap?.phase, .transcribing)

        useCase.syncCaptureState(.refining(mode: .text), captureID: activeCaptureID, livePreview: "正在说的话", streamingRefined: "润色中")
        await useCase.flushPendingPersistence()
        let refiningSnap = await store.readSnapshot()
        XCTAssertEqual(refiningSnap?.phase, .refining)
        XCTAssertEqual(refiningSnap?.previewText, "润色中")

        // 4. StopRecording forwards to captureActions when recording the authorized capture
        let wroteStop = await store.enqueueCommand(KeyboardBridgeCommand(kind: .stopRecording, sentAt: fixedNow.addingTimeInterval(2)))
        XCTAssertTrue(wroteStop)
        await useCase.processIncomingCommandFromStore()
        XCTAssertEqual(events, ["start", "stop"])

        // 5. Completed text publishes readyToInsert with unique deliveryID; subsequent .idle must not erase before ack
        useCase.syncCaptureState(.completed, captureID: activeCaptureID, completedText: "最终润色文本")
        await useCase.flushPendingPersistence()
        let readyOpt = await store.readSnapshot()
        let readySnapshot = try XCTUnwrap(readyOpt)
        XCTAssertEqual(readySnapshot.phase, .readyToInsert)
        XCTAssertEqual(readySnapshot.finalText, "最终润色文本")
        XCTAssertEqual(readySnapshot.deliveryCreatedAt, fixedNow)
        let deliveryID = try XCTUnwrap(readySnapshot.deliveryID)

        useCase.syncCaptureState(.idle, captureID: activeCaptureID)
        await useCase.flushPendingPersistence()
        let stillReady = await store.readSnapshot()
        XCTAssertEqual(stillReady?.phase, .readyToInsert)
        XCTAssertEqual(stillReady?.deliveryID, deliveryID)

        // 6. AckDelivery clears sensitive text and returns snapshot to .idle
        let wroteAck = await store.enqueueCommand(KeyboardBridgeCommand(kind: .ackDelivery(deliveryID: deliveryID), sentAt: fixedNow.addingTimeInterval(3)))
        XCTAssertTrue(wroteAck)
        await useCase.processIncomingCommandFromStore()
        let clearedOpt = await store.readSnapshot()
        let clearedSnapshot = try XCTUnwrap(clearedOpt)
        XCTAssertEqual(clearedSnapshot.phase, .idle)
        XCTAssertNil(clearedSnapshot.finalText)
        XCTAssertNil(clearedSnapshot.previewText)
        XCTAssertNil(clearedSnapshot.deliveryID)
        XCTAssertNil(clearedSnapshot.deliveryCreatedAt)

        // 7. Start another keyboard capture, then CancelRecording cancels and resets snapshot to .idle
        let secondStart = KeyboardBridgeCommand(kind: .startRecording, sentAt: fixedNow.addingTimeInterval(4))
        await useCase.handleCommand(secondStart)
        let wroteCancel = await store.enqueueCommand(KeyboardBridgeCommand(kind: .cancelRecording, sentAt: fixedNow.addingTimeInterval(5)))
        XCTAssertTrue(wroteCancel)
        await useCase.processIncomingCommandFromStore()
        XCTAssertEqual(events, ["start", "stop", "start", "cancel"])
        let afterCancel = await store.readSnapshot()
        XCTAssertEqual(afterCancel?.phase, .idle)

        useCase.stop()
        XCTAssertFalse(warmManager.isWarmActive)
    }

    func testConsecutiveStartAndStopCommandsInQueueAndConcurrentEnqueueDuringStartAreNeverLost() async throws {
        let store = KeyboardIPCStore(directoryURL: makeTempDirectory())
        let signal = InMemoryKeyboardSignal()
        let warmManager = FakeKeyboardWarmAudioManager()
        let base = Date(timeIntervalSince1970: 1_760_400_000)

        let state = Mutex<(isRecording: Bool, events: [String])>((false, []))
        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: {
                    let id = UUID()
                    // Simulate keyboard enqueueing a stopRecording command while host is mid-startRecording
                    let stopMidFlight = KeyboardBridgeCommand(
                        kind: .stopRecording,
                        sentAt: base.addingTimeInterval(0.05)
                    )
                    _ = await store.enqueueCommand(stopMidFlight)
                    state.withLock {
                        $0.isRecording = true
                        $0.events.append("start")
                    }
                    return id
                },
                stopCapture: {
                    state.withLock {
                        $0.isRecording = false
                        $0.events.append("stop")
                    }
                },
                cancelCapture: {
                    state.withLock {
                        $0.isRecording = false
                        $0.events.append("cancel")
                    }
                },
                isRecording: { state.withLock { $0.isRecording } }
            ),
            nowProvider: { base }
        )

        // Enqueue startRecording; while startTextCapture runs, stopRecording arrives in the queue.
        // Host acknowledging startRecording by ID MUST NOT delete the newly arrived stopRecording.
        let startCmd = KeyboardBridgeCommand(kind: .startRecording, sentAt: base)
        let enqueued = await store.enqueueCommand(startCmd)
        XCTAssertTrue(enqueued)

        await useCase.processIncomingCommandFromStore()

        let finalState = state.withLock { $0 }
        XCTAssertEqual(finalState.events, ["start", "stop"])
        XCTAssertFalse(finalState.isRecording)
        let remaining = await store.readPendingCommands()
        XCTAssertTrue(remaining.isEmpty)
        useCase.stop()
    }

    func testKeyboardStartDuringActivePrivateInAppCaptureIsRejectedAndNeverDisclosesPrivateText() async throws {
        let store = KeyboardIPCStore(directoryURL: makeTempDirectory())
        let signal = InMemoryKeyboardSignal()
        let warmManager = FakeKeyboardWarmAudioManager()

        // Simulate an ordinary private in-app .text capture already active.
        let privateCaptureID = UUID()
        let privateState = Mutex<(isRecording: Bool, stopCalled: Bool, cancelCalled: Bool)>((true, false, false))

        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: {
                    // Main app refuses to start a second capture while private capture is active.
                    return nil
                },
                stopCapture: { privateState.withLock { $0.stopCalled = true } },
                cancelCapture: { privateState.withLock { $0.cancelCalled = true } },
                isRecording: { privateState.withLock { $0.isRecording } }
            )
        )
        useCase.start()
        await useCase.flushPendingPersistence()

        // Both Darwin startRecording and deep-link start must reject without authorizing privateCaptureID.
        await useCase.handleCommand(KeyboardBridgeCommand(kind: .startRecording))
        let afterCmdOpt = await store.readSnapshot()
        let afterCmd = try XCTUnwrap(afterCmdOpt)
        XCTAssertEqual(afterCmd.phase, .error)
        XCTAssertNil(afterCmd.finalText)

        await useCase.handleDeepLink(action: .start)
        let afterDeepLinkOpt = await store.readSnapshot()
        let afterDeepLink = try XCTUnwrap(afterDeepLinkOpt)
        XCTAssertEqual(afterDeepLink.phase, .error)
        XCTAssertNil(afterDeepLink.finalText)

        // Keyboard stop/cancel commands must also NOT interfere with the unowned private capture.
        await useCase.handleCommand(KeyboardBridgeCommand(kind: .stopRecording))
        await useCase.handleCommand(KeyboardBridgeCommand(kind: .cancelRecording))
        XCTAssertFalse(privateState.withLock { $0.stopCalled })
        XCTAssertFalse(privateState.withLock { $0.cancelCalled })

        // Private capture continues through live preview, refining, and completion:
        // none of its private text may ever reach the App Group snapshot.
        useCase.syncCaptureState(.recording(mode: .text), captureID: privateCaptureID, livePreview: "机密内部口述")
        useCase.syncCaptureState(.refining(mode: .text), captureID: privateCaptureID, streamingRefined: "机密润色结果")
        privateState.withLock { $0.isRecording = false }
        useCase.syncCaptureState(.completed, captureID: privateCaptureID, completedText: "机密润色结果")
        await useCase.flushPendingPersistence()

        let finalSnap = await store.readSnapshot()
        XCTAssertNotEqual(finalSnap?.phase, .readyToInsert)
        XCTAssertNil(finalSnap?.previewText)
        XCTAssertNil(finalSnap?.finalText)
        XCTAssertNil(finalSnap?.deliveryID)

        useCase.stop()
    }

    func testUnrequestedInAppTextCaptureDoesNotPublishToKeyboard() async {
        let store = KeyboardIPCStore(directoryURL: makeTempDirectory())
        let signal = InMemoryKeyboardSignal()
        let warmManager = FakeKeyboardWarmAudioManager()
        let privateCaptureID = UUID()

        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: { UUID() },
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            )
        )
        useCase.start()
        await useCase.flushPendingPersistence()

        useCase.syncCaptureState(.recording(mode: .text), captureID: privateCaptureID, livePreview: "普通主App内录音")
        useCase.syncCaptureState(.transcribing, captureID: privateCaptureID, livePreview: "普通主App内录音")
        useCase.syncCaptureState(.refining(mode: .text), captureID: privateCaptureID, streamingRefined: "私密润色内容")
        useCase.syncCaptureState(.completed, captureID: privateCaptureID, completedText: "私密润色内容")
        await useCase.flushPendingPersistence()

        let snapshot = await store.readSnapshot()
        XCTAssertEqual(snapshot?.phase, .idle)
        XCTAssertNil(snapshot?.previewText)
        XCTAssertNil(snapshot?.finalText)
        XCTAssertNil(snapshot?.deliveryID)
        useCase.stop()
    }

    func testExternalActionButtonCaptureDeliversOnlyWhenKeyboardRecentlyActive() async throws {
        let store = KeyboardIPCStore(directoryURL: makeTempDirectory())
        let signal = InMemoryKeyboardSignal()
        let warmManager = FakeKeyboardWarmAudioManager()
        let nowBox = Mutex<Date>(Date(timeIntervalSince1970: 1_760_200_000))

        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: { UUID() },
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            ),
            keyboardPresenceWindowSeconds: 10,
            nowProvider: { nowBox.withLock { $0 } }
        )
        useCase.start()
        await useCase.flushPendingPersistence()

        let captureWithoutKeyboard = UUID()
        XCTAssertFalse(useCase.authorizeExternalTextCaptureIfKeyboardPresent(captureID: captureWithoutKeyboard))
        useCase.syncCaptureState(.recording(mode: .text), captureID: captureWithoutKeyboard)
        useCase.syncCaptureState(.completed, captureID: captureWithoutKeyboard, completedText: "未挂键盘时不应外发")
        await useCase.flushPendingPersistence()
        let beforePing = await store.readSnapshot()
        XCTAssertNil(beforePing?.finalText)

        await useCase.handleCommand(KeyboardBridgeCommand(kind: .ping))
        let captureWithKeyboard = UUID()
        XCTAssertTrue(useCase.authorizeExternalTextCaptureIfKeyboardPresent(captureID: captureWithKeyboard))
        useCase.syncCaptureState(.recording(mode: .text), captureID: captureWithKeyboard)
        useCase.syncCaptureState(.completed, captureID: captureWithKeyboard, completedText: "挂着键盘时的快捷上屏")
        await useCase.flushPendingPersistence()
        let afterPingOpt = await store.readSnapshot()
        let afterPing = try XCTUnwrap(afterPingOpt)
        XCTAssertEqual(afterPing.phase, .readyToInsert)
        XCTAssertEqual(afterPing.finalText, "挂着键盘时的快捷上屏")

        useCase.stop()
    }

    func testDeliveryTTLAutoPurgesEvenWithoutAckAndHeartbeatsDoNotRenewTTL() async throws {
        let store = KeyboardIPCStore(directoryURL: makeTempDirectory())
        let signal = InMemoryKeyboardSignal()
        let warmManager = FakeKeyboardWarmAudioManager()
        let nowBox = Mutex<Date>(Date(timeIntervalSince1970: 1_760_300_000))
        let captureID = UUID()

        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: { captureID },
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            ),
            heartbeatIntervalSeconds: 60,
            deliveryTTLSeconds: 0.15,
            nowProvider: { nowBox.withLock { $0 } }
        )
        useCase.start()
        await useCase.handleCommand(KeyboardBridgeCommand(kind: .startRecording))
        useCase.syncCaptureState(.recording(mode: .text), captureID: captureID)
        useCase.syncCaptureState(.completed, captureID: captureID, completedText: "短时待清理正文")
        await useCase.flushPendingPersistence()

        let readyOpt = await store.readSnapshot()
        let ready = try XCTUnwrap(readyOpt)
        XCTAssertEqual(ready.phase, .readyToInsert)
        XCTAssertEqual(ready.finalText, "短时待清理正文")

        nowBox.withLock { $0 = $0.addingTimeInterval(0.3) }
        try await Task.sleep(for: .milliseconds(250))
        await useCase.flushPendingPersistence()

        let purgedOpt = await store.readSnapshot()
        let purged = try XCTUnwrap(purgedOpt)
        XCTAssertEqual(purged.phase, .idle)
        XCTAssertNil(purged.finalText)
        XCTAssertNil(purged.previewText)
        XCTAssertNil(purged.deliveryID)
        useCase.stop()
    }

    func testDeepLinkKeyboardSessionShowsBannerAndStartsOrWarms() async {
        let store = KeyboardIPCStore(directoryURL: makeTempDirectory())
        let signal = InMemoryKeyboardSignal()
        let warmManager = FakeKeyboardWarmAudioManager()
        var startCount = 0

        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: {
                    startCount += 1
                    return UUID()
                },
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            )
        )

        await useCase.handleDeepLink(action: .warm)
        XCTAssertTrue(warmManager.isWarmActive)
        XCTAssertTrue(useCase.isKeyboardSessionBannerVisible)
        XCTAssertEqual(startCount, 0)

        useCase.dismissKeyboardSessionBanner()
        XCTAssertFalse(useCase.isKeyboardSessionBannerVisible)

        await useCase.handleDeepLink(action: .start)
        XCTAssertTrue(useCase.isKeyboardSessionBannerVisible)
        XCTAssertEqual(startCount, 1)

        useCase.stop()
    }

    func testTodoModeCapturesDoNotLeakToKeyboardDelivery() async {
        let store = KeyboardIPCStore(directoryURL: makeTempDirectory())
        let signal = InMemoryKeyboardSignal()
        let warmManager = FakeKeyboardWarmAudioManager()
        let captureID = UUID()

        let useCase = DefaultKeyboardBridgeUseCase(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeCaptureActions(
                startTextCapture: { captureID },
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            )
        )
        useCase.start()

        useCase.syncCaptureState(.recording(mode: .todo), captureID: captureID, livePreview: "私有待办")
        useCase.syncCaptureState(.completed, captureID: captureID, completedText: "私有待办")
        await useCase.flushPendingPersistence()

        let snapshot = await store.readSnapshot()
        XCTAssertNotEqual(snapshot?.phase, .readyToInsert)
        XCTAssertNil(snapshot?.finalText)
        useCase.stop()
    }
}

@MainActor
private final class FakeKeyboardWarmAudioManager: KeyboardWarmAudioSessionManaging {
    private(set) var isWarmActive: Bool = false
    func activateWarmSession() { isWarmActive = true }
    func deactivateWarmSession() { isWarmActive = false }
}

private final class InMemoryKeyboardSignal: KeyboardNotificationSignaling, Sendable {
    private let state = Mutex<[UUID: (name: String, handler: @Sendable () -> Void)]>([:])

    func post(name: String) {
        let handlers = state.withLock { map in
            map.values.filter { $0.name == name }.map(\.handler)
        }
        for handler in handlers {
            handler()
        }
    }

    @discardableResult
    func observe(name: String, handler: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        state.withLock { $0[id] = (name, handler) }
        return id
    }

    func removeObserver(id: UUID) {
        _ = state.withLock { $0.removeValue(forKey: id) }
    }
}
