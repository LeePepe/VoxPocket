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

        // 1. Ping refreshes host heartbeat
        XCTAssertTrue(store.writeCommand(KeyboardBridgeCommand(kind: .ping, sentAt: fixedNow)))
        await coordinator.processIncomingCommandFromStore()
        let afterPing = try XCTUnwrap(store.readSnapshot())
        XCTAssertEqual(afterPing.hostHeartbeatAt, fixedNow)
        XCTAssertNil(store.readCommand())

        // 2. StartRecording activates warm audio session and starts .text capture
        let startCmd = KeyboardBridgeCommand(kind: .startRecording, sentAt: fixedNow)
        XCTAssertTrue(store.writeCommand(startCmd))
        await coordinator.processIncomingCommandFromStore()
        XCTAssertEqual(events, ["start"])
        XCTAssertTrue(warmManager.isWarmActive)
        XCTAssertTrue(coordinator.isWarmSessionActive)

        // Duplicate command ID must be ignored idempotently
        await coordinator.handleCommand(startCmd)
        XCTAssertEqual(events, ["start"])

        // 3. State sync moves through listening -> transcribing -> refining -> readyToInsert
        coordinator.syncCaptureState(.recording(mode: .text), livePreview: "正在说的话")
        XCTAssertEqual(store.readSnapshot()?.phase, .listening)
        XCTAssertEqual(store.readSnapshot()?.previewText, "正在说的话")

        coordinator.syncCaptureState(.transcribing, livePreview: "正在说的话")
        XCTAssertEqual(store.readSnapshot()?.phase, .transcribing)

        coordinator.syncCaptureState(.refining(mode: .text), livePreview: "正在说的话", streamingRefined: "润色中")
        XCTAssertEqual(store.readSnapshot()?.phase, .refining)
        XCTAssertEqual(store.readSnapshot()?.previewText, "润色中")

        // 4. StopRecording forwards to captureActions when recording
        XCTAssertTrue(store.writeCommand(KeyboardBridgeCommand(kind: .stopRecording, sentAt: fixedNow)))
        await coordinator.processIncomingCommandFromStore()
        XCTAssertEqual(events, ["start", "stop"])

        // 5. Completed text publishes readyToInsert with unique deliveryID; subsequent .idle must not erase before ack
        coordinator.syncCaptureState(.completed, completedText: "最终润色文本")
        let readySnapshot = try XCTUnwrap(store.readSnapshot())
        XCTAssertEqual(readySnapshot.phase, .readyToInsert)
        XCTAssertEqual(readySnapshot.finalText, "最终润色文本")
        let deliveryID = try XCTUnwrap(readySnapshot.deliveryID)

        coordinator.syncCaptureState(.idle)
        XCTAssertEqual(store.readSnapshot()?.phase, .readyToInsert)
        XCTAssertEqual(store.readSnapshot()?.deliveryID, deliveryID)

        // 6. AckDelivery clears sensitive text and returns snapshot to .idle
        XCTAssertTrue(store.writeCommand(KeyboardBridgeCommand(kind: .ackDelivery(deliveryID: deliveryID), sentAt: fixedNow)))
        await coordinator.processIncomingCommandFromStore()
        let clearedSnapshot = try XCTUnwrap(store.readSnapshot())
        XCTAssertEqual(clearedSnapshot.phase, .idle)
        XCTAssertNil(clearedSnapshot.finalText)
        XCTAssertNil(clearedSnapshot.previewText)
        XCTAssertNil(clearedSnapshot.deliveryID)

        // 7. CancelRecording cancels capture and resets snapshot to .idle
        XCTAssertTrue(store.writeCommand(KeyboardBridgeCommand(kind: .cancelRecording, sentAt: fixedNow)))
        await coordinator.processIncomingCommandFromStore()
        XCTAssertEqual(events, ["start", "stop", "cancel"])
        XCTAssertEqual(store.readSnapshot()?.phase, .idle)

        coordinator.stop()
        XCTAssertFalse(warmManager.isWarmActive)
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

    func testTodoModeCapturesDoNotLeakToKeyboardDelivery() {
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

        let snapshot = store.readSnapshot()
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
