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

    func testCommandRoundTripAndClear() async throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let deliveryID = UUID()
        let command = KeyboardBridgeCommand(
            kind: .ackDelivery(deliveryID: deliveryID),
            sentAt: Date(timeIntervalSince1970: 1_760_000_010)
        )

        let wrote = await store.writeCommand(command)
        XCTAssertTrue(wrote)
        let loadedOpt = await store.readCommand()
        let loaded = try XCTUnwrap(loadedOpt)
        XCTAssertEqual(loaded.id, command.id)
        XCTAssertEqual(loaded.kind, .ackDelivery(deliveryID: deliveryID))

        await store.clearCommand()
        let cleared = await store.readCommand()
        XCTAssertNil(cleared)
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

        let purgedBeforeExpiry = await store.purgeExpiredDeliveryIfNeeded(now: createdAt.addingTimeInterval(110), maxAge: 120)
        XCTAssertFalse(purgedBeforeExpiry)
        let purgedAfterExpiry = await store.purgeExpiredDeliveryIfNeeded(now: createdAt.addingTimeInterval(125), maxAge: 120)
        XCTAssertTrue(purgedAfterExpiry)

        let cleanedOpt = await store.readSnapshot()
        let cleaned = try XCTUnwrap(cleanedOpt)
        XCTAssertEqual(cleaned.phase, .idle)
        XCTAssertNil(cleaned.finalText)
        XCTAssertNil(cleaned.previewText)
        XCTAssertNil(cleaned.deliveryID)
        XCTAssertNil(cleaned.deliveryCreatedAt)
        XCTAssertEqual(cleaned.hostHeartbeatAt, heartbeatAt)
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
