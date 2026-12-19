import XCTest
import CoreModels
import KeyboardIPC
import Synchronization
import UseCases
@testable import VoxPocket

@MainActor
final class KeyboardBridgeHostCoordinatorTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxpocket-keyboard-host-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        super.tearDown()
    }

    func testCommandLifecyclePingStartStopCancelAndAck() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let signal = InMemoryNotificationSignal()
        let warmManager = FakeWarmAudioSessionManager()

        var isRecording = false
        var events: [String] = []
        let fixedNow = Date(timeIntervalSince1970: 1_760_100_000)

        let coordinator = KeyboardBridgeHostCoordinator(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeHostCoordinator.CaptureActions(
                startTextCapture: {
                    isRecording = true
                    events.append("start")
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

        coordinator.start(observing: nil)
        await coordinator.flushPendingPersistence()

        // 1. Ping refreshes host heartbeat
        let wrotePing = await store.writeCommand(KeyboardBridgeCommand(kind: .ping, sentAt: fixedNow))
        XCTAssertTrue(wrotePing)
        await coordinator.processIncomingCommandFromStore()
        let afterPingOpt = await store.readSnapshot()
        let afterPing = try XCTUnwrap(afterPingOpt)
        XCTAssertEqual(afterPing.hostHeartbeatAt, fixedNow)
        let remainingPing = await store.readCommand()
        XCTAssertNil(remainingPing)

        // 2. StartRecording activates warm audio session and starts .text capture
        let startCmd = KeyboardBridgeCommand(kind: .startRecording, sentAt: fixedNow)
        let wroteStart = await store.writeCommand(startCmd)
        XCTAssertTrue(wroteStart)
        await coordinator.processIncomingCommandFromStore()
        XCTAssertEqual(events, ["start"])
        XCTAssertTrue(warmManager.isWarmActive)
        XCTAssertTrue(coordinator.isWarmSessionActive)

        // Duplicate command ID must be ignored idempotently
        await coordinator.handleCommand(startCmd)
        XCTAssertEqual(events, ["start"])

        // 3. State sync moves through listening -> transcribing -> refining -> readyToInsert
        coordinator.syncCaptureState(.recording(mode: .text), livePreview: "正在说的话")
        await coordinator.flushPendingPersistence()
        let listeningSnap = await store.readSnapshot()
        XCTAssertEqual(listeningSnap?.phase, .listening)
        XCTAssertEqual(listeningSnap?.previewText, "正在说的话")

        coordinator.syncCaptureState(.transcribing, livePreview: "正在说的话")
        await coordinator.flushPendingPersistence()
        let transcribingSnap = await store.readSnapshot()
        XCTAssertEqual(transcribingSnap?.phase, .transcribing)

        coordinator.syncCaptureState(.refining(mode: .text), livePreview: "正在说的话", streamingRefined: "润色中")
        await coordinator.flushPendingPersistence()
        let refiningSnap = await store.readSnapshot()
        XCTAssertEqual(refiningSnap?.phase, .refining)
        XCTAssertEqual(refiningSnap?.previewText, "润色中")

        // 4. StopRecording forwards to captureActions when recording
        let wroteStop = await store.writeCommand(KeyboardBridgeCommand(kind: .stopRecording, sentAt: fixedNow))
        XCTAssertTrue(wroteStop)
        await coordinator.processIncomingCommandFromStore()
        XCTAssertEqual(events, ["start", "stop"])

        // 5. Completed text publishes readyToInsert with unique deliveryID; subsequent .idle must not erase before ack
        coordinator.syncCaptureState(.completed, completedText: "最终润色文本")
        await coordinator.flushPendingPersistence()
        let readySnapshotOpt = await store.readSnapshot()
        let readySnapshot = try XCTUnwrap(readySnapshotOpt)
        XCTAssertEqual(readySnapshot.phase, .readyToInsert)
        XCTAssertEqual(readySnapshot.finalText, "最终润色文本")
        XCTAssertEqual(readySnapshot.deliveryCreatedAt, fixedNow)
        let deliveryID = try XCTUnwrap(readySnapshot.deliveryID)

        coordinator.syncCaptureState(.idle)
        await coordinator.flushPendingPersistence()
        let stillReady = await store.readSnapshot()
        XCTAssertEqual(stillReady?.phase, .readyToInsert)
        XCTAssertEqual(stillReady?.deliveryID, deliveryID)

        // 6. AckDelivery clears sensitive text and returns snapshot to .idle
        let wroteAck = await store.writeCommand(KeyboardBridgeCommand(kind: .ackDelivery(deliveryID: deliveryID), sentAt: fixedNow))
        XCTAssertTrue(wroteAck)
        await coordinator.processIncomingCommandFromStore()
        let clearedSnapshotOpt = await store.readSnapshot()
        let clearedSnapshot = try XCTUnwrap(clearedSnapshotOpt)
        XCTAssertEqual(clearedSnapshot.phase, .idle)
        XCTAssertNil(clearedSnapshot.finalText)
        XCTAssertNil(clearedSnapshot.previewText)
        XCTAssertNil(clearedSnapshot.deliveryID)
        XCTAssertNil(clearedSnapshot.deliveryCreatedAt)

        // 7. CancelRecording cancels capture and resets snapshot to .idle
        let wroteCancel = await store.writeCommand(KeyboardBridgeCommand(kind: .cancelRecording, sentAt: fixedNow))
        XCTAssertTrue(wroteCancel)
        await coordinator.processIncomingCommandFromStore()
        XCTAssertEqual(events, ["start", "stop", "cancel"])
        let afterCancel = await store.readSnapshot()
        XCTAssertEqual(afterCancel?.phase, .idle)

        coordinator.stop()
        XCTAssertFalse(warmManager.isWarmActive)
    }

    func testUnrequestedInAppTextCaptureDoesNotPublishToKeyboard() async {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let signal = InMemoryNotificationSignal()
        let warmManager = FakeWarmAudioSessionManager()

        let coordinator = KeyboardBridgeHostCoordinator(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeHostCoordinator.CaptureActions(
                startTextCapture: {},
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            )
        )
        coordinator.start(observing: nil)
        await coordinator.flushPendingPersistence()

        // Ordinary in-app .text capture with no keyboard request must NOT disclose text to App Group.
        coordinator.syncCaptureState(.recording(mode: .text), livePreview: "普通主App内录音")
        coordinator.syncCaptureState(.transcribing, livePreview: "普通主App内录音")
        coordinator.syncCaptureState(.refining(mode: .text), streamingRefined: "私密润色内容")
        coordinator.syncCaptureState(.completed, completedText: "私密润色内容")
        await coordinator.flushPendingPersistence()

        let snapshot = await store.readSnapshot()
        XCTAssertEqual(snapshot?.phase, .idle)
        XCTAssertNil(snapshot?.previewText)
        XCTAssertNil(snapshot?.finalText)
        XCTAssertNil(snapshot?.deliveryID)
        coordinator.stop()
    }

    func testExternalActionButtonCaptureDeliversOnlyWhenKeyboardRecentlyActive() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let signal = InMemoryNotificationSignal()
        let warmManager = FakeWarmAudioSessionManager()
        let nowBox = Mutex<Date>(Date(timeIntervalSince1970: 1_760_200_000))

        let coordinator = KeyboardBridgeHostCoordinator(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeHostCoordinator.CaptureActions(
                startTextCapture: {},
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            ),
            keyboardPresenceWindowSeconds: 10,
            nowProvider: { nowBox.withLock { $0 } }
        )
        coordinator.start(observing: nil)
        await coordinator.flushPendingPersistence()

        // Without recent keyboard activity, external capture stays private to main app.
        coordinator.authorizeExternalTextCaptureIfKeyboardPresent()
        coordinator.syncCaptureState(.recording(mode: .text))
        coordinator.syncCaptureState(.completed, completedText: "未挂键盘时不应外发")
        await coordinator.flushPendingPersistence()
        let beforePing = await store.readSnapshot()
        XCTAssertNil(beforePing?.finalText)

        // Keyboard pings (active in another app), then Action Button triggers .text capture.
        await coordinator.handleCommand(KeyboardBridgeCommand(kind: .ping))
        coordinator.authorizeExternalTextCaptureIfKeyboardPresent()
        coordinator.syncCaptureState(.recording(mode: .text))
        coordinator.syncCaptureState(.completed, completedText: "挂着键盘时的快捷上屏")
        await coordinator.flushPendingPersistence()
        let afterPingOpt = await store.readSnapshot()
        let afterPing = try XCTUnwrap(afterPingOpt)
        XCTAssertEqual(afterPing.phase, .readyToInsert)
        XCTAssertEqual(afterPing.finalText, "挂着键盘时的快捷上屏")

        coordinator.stop()
    }

    func testDeliveryTTLAutoPurgesEvenWithoutAckAndHeartbeatsDoNotRenewTTL() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let signal = InMemoryNotificationSignal()
        let warmManager = FakeWarmAudioSessionManager()
        let nowBox = Mutex<Date>(Date(timeIntervalSince1970: 1_760_300_000))

        let coordinator = KeyboardBridgeHostCoordinator(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeHostCoordinator.CaptureActions(
                startTextCapture: {},
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            ),
            heartbeatIntervalSeconds: 60,
            deliveryTTLSeconds: 0.15,
            nowProvider: { nowBox.withLock { $0 } }
        )
        coordinator.start(observing: nil)
        await coordinator.handleCommand(KeyboardBridgeCommand(kind: .startRecording))
        coordinator.syncCaptureState(.recording(mode: .text))
        coordinator.syncCaptureState(.completed, completedText: "短时待清理正文")
        await coordinator.flushPendingPersistence()

        let readyOpt = await store.readSnapshot()
        let ready = try XCTUnwrap(readyOpt)
        XCTAssertEqual(ready.phase, .readyToInsert)
        XCTAssertEqual(ready.finalText, "短时待清理正文")

        // Advance logical clock past TTL and wait for host timer to fire
        nowBox.withLock { $0 = $0.addingTimeInterval(0.3) }
        try await Task.sleep(for: .milliseconds(250))
        await coordinator.flushPendingPersistence()

        let purgedOpt = await store.readSnapshot()
        let purged = try XCTUnwrap(purgedOpt)
        XCTAssertEqual(purged.phase, .idle)
        XCTAssertNil(purged.finalText)
        XCTAssertNil(purged.previewText)
        XCTAssertNil(purged.deliveryID)
        coordinator.stop()
    }

    func testDeepLinkKeyboardSessionShowsBannerAndStartsOrWarms() async {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let signal = InMemoryNotificationSignal()
        let warmManager = FakeWarmAudioSessionManager()
        var startCount = 0

        let coordinator = KeyboardBridgeHostCoordinator(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeHostCoordinator.CaptureActions(
                startTextCapture: { startCount += 1 },
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            )
        )

        await coordinator.handleDeepLink(action: .warm)
        XCTAssertTrue(warmManager.isWarmActive)
        XCTAssertTrue(coordinator.isKeyboardSessionBannerVisible)
        XCTAssertEqual(startCount, 0)

        coordinator.dismissKeyboardSessionBanner()
        XCTAssertFalse(coordinator.isKeyboardSessionBannerVisible)

        await coordinator.handleDeepLink(action: .start)
        XCTAssertTrue(coordinator.isKeyboardSessionBannerVisible)
        XCTAssertEqual(startCount, 1)

        coordinator.stop()
    }

    func testTodoModeCapturesDoNotLeakToKeyboardDelivery() async {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let signal = InMemoryNotificationSignal()
        let warmManager = FakeWarmAudioSessionManager()

        let coordinator = KeyboardBridgeHostCoordinator(
            store: store,
            notifications: signal,
            warmAudioManager: warmManager,
            captureActions: KeyboardBridgeHostCoordinator.CaptureActions(
                startTextCapture: {},
                stopCapture: {},
                cancelCapture: {},
                isRecording: { false }
            )
        )
        coordinator.start(observing: nil)

        coordinator.syncCaptureState(.recording(mode: .todo), livePreview: "私有待办")
        coordinator.syncCaptureState(.completed, completedText: "私有待办")
        await coordinator.flushPendingPersistence()

        let snapshot = await store.readSnapshot()
        XCTAssertNotEqual(snapshot?.phase, .readyToInsert)
        XCTAssertNil(snapshot?.finalText)
        coordinator.stop()
    }
}

@MainActor
private final class FakeWarmAudioSessionManager: KeyboardWarmAudioSessionManaging {
    private(set) var isWarmActive: Bool = false
    func activateWarmSession() { isWarmActive = true }
    func deactivateWarmSession() { isWarmActive = false }
}

private final class InMemoryNotificationSignal: KeyboardNotificationSignaling, Sendable {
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
