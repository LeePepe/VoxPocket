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

    func testSnapshotRoundTripAndAudioBarNormalization() throws {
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
            errorMessage: nil,
            hostHeartbeatAt: now,
            updatedAt: now
        )

        XCTAssertTrue(store.writeSnapshot(snapshot))
        let loaded = try XCTUnwrap(store.readSnapshot())
        XCTAssertEqual(loaded.sessionID, sessionID)
        XCTAssertEqual(loaded.phase, .readyToInsert)
        XCTAssertEqual(loaded.audioBars, [0.0, 0.25, 1.0, 0.0, 0.0])
        XCTAssertEqual(loaded.previewText, "实时预览")
        XCTAssertEqual(loaded.finalText, "已润色文本")
        XCTAssertEqual(loaded.deliveryID, deliveryID)
        XCTAssertEqual(loaded.hostHeartbeatAt, now)
        XCTAssertEqual(loaded.updatedAt, now)
    }

    func testCommandRoundTripAndClear() throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let deliveryID = UUID()
        let command = KeyboardBridgeCommand(
            kind: .ackDelivery(deliveryID: deliveryID),
            sentAt: Date(timeIntervalSince1970: 1_760_000_010)
        )

        XCTAssertTrue(store.writeCommand(command))
        let loaded = try XCTUnwrap(store.readCommand())
        XCTAssertEqual(loaded.id, command.id)
        XCTAssertEqual(loaded.kind, .ackDelivery(deliveryID: deliveryID))

        store.clearCommand()
        XCTAssertNil(store.readCommand())
    }

    func testCorruptedOrUnsupportedSchemaSnapshotFailsSafeToNil() throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let snapshotURL = try XCTUnwrap(store.snapshotURL)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)

        try Data("not-valid-json".utf8).write(to: snapshotURL)
        XCTAssertNil(store.readSnapshot())

        let futureVersionSnapshot = KeyboardBridgeSnapshot(
            schemaVersion: KeyboardBridgeConstants.schemaVersion + 99,
            phase: .listening
        )
        XCTAssertTrue(store.writeSnapshot(futureVersionSnapshot))
        XCTAssertNil(store.readSnapshot())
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

    func testDeliveryConsumerIsIdempotentAndRejectsDuplicateOrExpiredDeliveries() {
        let now = Date(timeIntervalSince1970: 1_760_000_200)
        let deliveryID = UUID()
        let snapshot = KeyboardBridgeSnapshot(
            phase: .readyToInsert,
            finalText: "直接上屏内容",
            deliveryID: deliveryID,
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
            updatedAt: now.addingTimeInterval(5)
        )
        let second = first.consumer.evaluate(snapshot: nextSnapshot, now: now.addingTimeInterval(6))
        XCTAssertTrue(second.didConsume)
        XCTAssertEqual(second.deliveryID, nextDeliveryID)
        XCTAssertEqual(second.textToInsert, "下一条内容")
    }

    func testPurgeExpiredDeliveryClearsFinalTextAndPreservesHeartbeat() throws {
        let store = KeyboardIPCStore(directoryURL: tempDirectory)
        let createdAt = Date(timeIntervalSince1970: 1_760_000_300)
        let snapshot = KeyboardBridgeSnapshot(
            phase: .readyToInsert,
            previewText: "预览",
            finalText: "敏感正文",
            deliveryID: UUID(),
            hostHeartbeatAt: createdAt,
            updatedAt: createdAt
        )
        XCTAssertTrue(store.writeSnapshot(snapshot))

        XCTAssertFalse(store.purgeExpiredDeliveryIfNeeded(now: createdAt.addingTimeInterval(30), maxAge: 120))
        XCTAssertTrue(store.purgeExpiredDeliveryIfNeeded(now: createdAt.addingTimeInterval(150), maxAge: 120))

        let cleaned = try XCTUnwrap(store.readSnapshot())
        XCTAssertEqual(cleaned.phase, .idle)
        XCTAssertNil(cleaned.finalText)
        XCTAssertNil(cleaned.previewText)
        XCTAssertNil(cleaned.deliveryID)
        XCTAssertEqual(cleaned.hostHeartbeatAt, createdAt)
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
