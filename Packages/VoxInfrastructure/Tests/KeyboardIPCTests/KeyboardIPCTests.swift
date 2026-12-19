import XCTest
@testable import KeyboardIPC

final class KeyboardIPCTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("voxpocket-keyboard-ipc-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        super.tearDown()
    }

    func testSnapshotRoundTripAndAudioBarNormalization() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let sessionID = UUID()
        let deliveryID = UUID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let snapshot = KeyboardBridgeSnapshot(
            sessionID: sessionID,
            phase: .readyToInsert,
            audioBars: [-0.5, 0.25, 1.8, Double.nan],
            previewText: "实时预览",
            finalText: "已润色文本",
            deliveryID: deliveryID,
            deliveryCreatedAt: now,
            errorMessage: nil,
            hostHeartbeatAt: now,
            updatedAt: now
        )

        let wrote = await store.writeSnapshot(snapshot)
        XCTAssertTrue(wrote)
        let loadedOpt = await store.readSnapshot()
        let loaded = try XCTUnwrap(loadedOpt)
        XCTAssertEqual(loaded.sessionID, sessionID)
        XCTAssertEqual(loaded.phase, .readyToInsert)
        XCTAssertEqual(loaded.audioBars, [0.0, 0.25, 1.0, 0.0, 0.0])
        XCTAssertEqual(loaded.previewText, "实时预览")
        XCTAssertEqual(loaded.finalText, "已润色文本")
        XCTAssertEqual(loaded.deliveryID, deliveryID)
        XCTAssertEqual(loaded.deliveryCreatedAt, now)
        XCTAssertEqual(loaded.hostHeartbeatAt, now)
        XCTAssertEqual(loaded.updatedAt, now)
    }

    func testQueuedCommandsPreserveConsecutiveWritesAndAcknowledgeByIDOnly() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let base = Date(timeIntervalSince1970: 1_760_000_010)
        let startCmd = KeyboardBridgeCommand(kind: .startRecording, sentAt: base)
        let stopCmd = KeyboardBridgeCommand(kind: .stopRecording, sentAt: base.addingTimeInterval(0.05))
        let cancelCmd = KeyboardBridgeCommand(kind: .cancelRecording, sentAt: base.addingTimeInterval(0.10))

        let w1 = await store.enqueueCommand(startCmd)
        let w2 = await store.enqueueCommand(stopCmd)
        let w3 = await store.enqueueCommand(cancelCmd)
        XCTAssertTrue(w1 && w2 && w3)

        let pending = await store.readPendingCommands()
        XCTAssertEqual(pending.map(\.id), [startCmd.id, stopCmd.id, cancelCmd.id])
        XCTAssertEqual(pending.map(\.kind), [.startRecording, .stopRecording, .cancelRecording])

        // Acknowledging startCmd must NOT delete unread stopCmd / cancelCmd
        let ackedFirst = await store.acknowledgeCommand(id: startCmd.id)
        XCTAssertTrue(ackedFirst)
        let remainingAfterFirst = await store.readPendingCommands()
        XCTAssertEqual(remainingAfterFirst.map(\.id), [stopCmd.id, cancelCmd.id])

        // Acknowledging remaining commands drains queue cleanly
        let ackedSecond = await store.acknowledgeCommand(id: stopCmd.id)
        let ackedThird = await store.acknowledgeCommand(id: cancelCmd.id)
        XCTAssertTrue(ackedSecond && ackedThird)
        let drained = await store.readPendingCommands()
        XCTAssertTrue(drained.isEmpty)
    }

    func testCorruptedOrUnsupportedSchemaSnapshotFailsSafeToNil() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let snapshotURL = try XCTUnwrap(store.snapshotURL)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        try Data("not-valid-json".utf8).write(to: snapshotURL)
        let corrupted = await store.readSnapshot()
        XCTAssertNil(corrupted)

        let futureVersionSnapshot = KeyboardBridgeSnapshot(
            schemaVersion: KeyboardBridgeConstants.schemaVersion + 99,
            phase: .listening
        )
        let wrote = await store.writeSnapshot(futureVersionSnapshot)
        XCTAssertTrue(wrote)
        let unsupported = await store.readSnapshot()
        XCTAssertNil(unsupported)
    }

    func testHeartbeatFreshnessWindow() {
        let base = Date(timeIntervalSince1970: 1_760_000_100)
        let fresh = KeyboardBridgeSnapshot.idle(hostHeartbeatAt: base.addingTimeInterval(-3), updatedAt: base)
        XCTAssertTrue(fresh.isHostHeartbeatFresh(now: base, maxAge: 8))

        let stale = KeyboardBridgeSnapshot.idle(hostHeartbeatAt: base.addingTimeInterval(-9), updatedAt: base)
        XCTAssertFalse(stale.isHostHeartbeatFresh(now: base, maxAge: 8))

        let missing = KeyboardBridgeSnapshot.idle(hostHeartbeatAt: nil, updatedAt: base)
        XCTAssertFalse(missing.isHostHeartbeatFresh(now: base, maxAge: 8))
    }

    func testHeartbeatRefreshDoesNotExtendDeliveryTTL() {
        let createdAt = Date(timeIntervalSince1970: 1_760_000_200)
        let deliveryID = UUID()
        let snapshot = KeyboardBridgeSnapshot(
            phase: .readyToInsert,
            finalText: "待上屏文本",
            deliveryID: deliveryID,
            deliveryCreatedAt: createdAt,
            hostHeartbeatAt: createdAt,
            updatedAt: createdAt
        )

        let afterHeartbeat = snapshot.withHostHeartbeat(createdAt.addingTimeInterval(115))
        XCTAssertEqual(afterHeartbeat.deliveryCreatedAt, createdAt)
        XCTAssertFalse(afterHeartbeat.isDeliveryExpired(now: createdAt.addingTimeInterval(115), maxAge: 120))

        let afterExpiry = afterHeartbeat.withHostHeartbeat(createdAt.addingTimeInterval(125))
        XCTAssertEqual(afterExpiry.deliveryCreatedAt, createdAt)
        XCTAssertTrue(afterExpiry.isDeliveryExpired(now: createdAt.addingTimeInterval(125), maxAge: 120))
        XCTAssertNil(afterExpiry.pendingDelivery(lastConsumedDeliveryID: nil, now: createdAt.addingTimeInterval(125), maxAge: 120))
    }

    func testDeliveryConsumerIsIdempotentAndRejectsDuplicateOrExpiredDeliveries() {
        let now = Date(timeIntervalSince1970: 1_760_000_200)
        let deliveryID = UUID()
        let snapshot = KeyboardBridgeSnapshot(
            phase: .readyToInsert,
            finalText: "直接上屏内容",
            deliveryID: deliveryID,
            deliveryCreatedAt: now,
            updatedAt: now
        )

        let consumer = KeyboardDeliveryConsumer()
        let first = consumer.evaluate(snapshot: snapshot, now: now.addingTimeInterval(2))
        XCTAssertTrue(first.didConsume)
        XCTAssertEqual(first.deliveryID, deliveryID)
        XCTAssertEqual(first.textToInsert, "直接上屏内容")
        XCTAssertNil(consumer.lastConsumedDeliveryID, "原值类型消费者不应被原地修改")

        let duplicate = first.consumer.evaluate(snapshot: snapshot, now: now.addingTimeInterval(3))
        XCTAssertFalse(duplicate.didConsume)
        XCTAssertNil(duplicate.textToInsert)

        let expired = consumer.evaluate(
            snapshot: snapshot,
            now: now.addingTimeInterval(KeyboardBridgeConstants.defaultDeliveryTTL + 5)
        )
        XCTAssertFalse(expired.didConsume)

        let nextDeliveryID = UUID()
        let nextSnapshot = KeyboardBridgeSnapshot(
            phase: .readyToInsert,
            finalText: "下一条内容",
            deliveryID: nextDeliveryID,
            deliveryCreatedAt: now.addingTimeInterval(5),
            updatedAt: now.addingTimeInterval(5)
        )
        let second = first.consumer.evaluate(snapshot: nextSnapshot, now: now.addingTimeInterval(6))
        XCTAssertTrue(second.didConsume)
        XCTAssertEqual(second.deliveryID, nextDeliveryID)
        XCTAssertEqual(second.textToInsert, "下一条内容")
    }

    func testPurgeExpiredDeliveryClearsFinalTextEvenAfterHeartbeats() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let createdAt = Date(timeIntervalSince1970: 1_760_000_300)
        let snapshot = KeyboardBridgeSnapshot(
            phase: .readyToInsert,
            previewText: "预览",
            finalText: "敏感正文",
            deliveryID: UUID(),
            deliveryCreatedAt: createdAt,
            hostHeartbeatAt: createdAt,
            updatedAt: createdAt
        )
        let wroteInitial = await store.writeSnapshot(snapshot)
        XCTAssertTrue(wroteInitial)

        // Simulate heartbeat refresh at +100s (must not extend deliveryCreatedAt)
        let heartbeatAt = createdAt.addingTimeInterval(100)
        let wroteHeartbeat = await store.writeSnapshot(snapshot.withHostHeartbeat(heartbeatAt))
        XCTAssertTrue(wroteHeartbeat)

        let purgedBeforeExpiry = await store.purgeExpiredSensitiveContentIfNeeded(
            now: createdAt.addingTimeInterval(110),
            deliveryMaxAge: 120
        )
        XCTAssertFalse(purgedBeforeExpiry)
        let purgedAfterExpiry = await store.purgeExpiredSensitiveContentIfNeeded(
            now: createdAt.addingTimeInterval(125),
            deliveryMaxAge: 120
        )
        XCTAssertTrue(purgedAfterExpiry)

        let cleanedOpt = await store.readSnapshot()
        let cleaned = try XCTUnwrap(cleanedOpt)
        XCTAssertEqual(cleaned.phase, .idle)
        XCTAssertNil(cleaned.finalText)
        XCTAssertNil(cleaned.previewText)
        XCTAssertNil(cleaned.deliveryID)
        XCTAssertNil(cleaned.deliveryCreatedAt)
    }

    func testPurgeExpiresAndRecoversSensitivePreviewTextAcrossAllActivePhases() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let startedAt = Date(timeIntervalSince1970: 1_760_000_400)

        for phase: KeyboardBridgePhase in [.listening, .transcribing, .refining] {
            let activeSnapshot = KeyboardBridgeSnapshot(
                phase: phase,
                audioBars: [0.3, 0.5, 0.8, 0.5, 0.3],
                previewText: "未完成的敏感实时转写",
                hostHeartbeatAt: startedAt,
                updatedAt: startedAt
            )
            let wrote = await store.writeSnapshot(activeSnapshot)
            XCTAssertTrue(wrote)

            // Still within previewMaxAge: not expired yet
            let purgedEarly = await store.purgeExpiredSensitiveContentIfNeeded(
                now: startedAt.addingTimeInterval(30),
                previewMaxAge: 60
            )
            XCTAssertFalse(purgedEarly)

            // Host died and previewMaxAge elapsed: keyboard purge cleans previewText and resets to idle
            let purgedLate = await store.purgeExpiredSensitiveContentIfNeeded(
                now: startedAt.addingTimeInterval(65),
                previewMaxAge: 60
            )
            XCTAssertTrue(purgedLate)

            let afterExpiryOpt = await store.readSnapshot()
            let afterExpiry = try XCTUnwrap(afterExpiryOpt)
            XCTAssertEqual(afterExpiry.phase, .idle)
            XCTAssertNil(afterExpiry.previewText)
            XCTAssertNil(afterExpiry.finalText)

            // Startup recovery clears abandoned active phase immediately even before TTL expiry
            let wroteAgain = await store.writeSnapshot(activeSnapshot)
            XCTAssertTrue(wroteAgain)
            let recovered = await store.purgeExpiredSensitiveContentIfNeeded(
                now: startedAt.addingTimeInterval(5),
                previewMaxAge: 60,
                recoverAbandonedActiveSession: true
            )
            XCTAssertTrue(recovered)
            let afterRecoveryOpt = await store.readSnapshot()
            let afterRecovery = try XCTUnwrap(afterRecoveryOpt)
            XCTAssertEqual(afterRecovery.phase, .idle)
            XCTAssertNil(afterRecovery.previewText)
            XCTAssertNil(afterRecovery.hostHeartbeatAt)
        }
    }

    func testAudioBarsFromLevelProducesSymmetricNormalizedFiveBars() {
        let bars = KeyboardBridgeSnapshot.audioBars(fromLevel: 0.5)
        XCTAssertEqual(bars.count, 5)
        XCTAssertEqual(bars[0], bars[4], accuracy: 0.0001)
        XCTAssertEqual(bars[1], bars[3], accuracy: 0.0001)
        XCTAssertGreaterThan(bars[2], bars[1])
        XCTAssertGreaterThan(bars[1], bars[0])

        XCTAssertEqual(KeyboardBridgeSnapshot.audioBars(fromLevel: .nan), [0, 0, 0, 0, 0])
    }

    func testKeyboardSessionURLConstruction() {
        XCTAssertEqual(
            KeyboardBridgeConstants.keyboardSessionURL(action: "start")?.absoluteString,
            "voxpocket://keyboardSession?action=start"
        )
        XCTAssertEqual(
            KeyboardBridgeConstants.keyboardSessionURL(action: "warm")?.absoluteString,
            "voxpocket://keyboardSession?action=warm"
        )
    }
}
