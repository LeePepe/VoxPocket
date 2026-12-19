import Foundation

/// 键盘端幂等消费状态机（纯值类型 + 不可变转移）。
///
/// 负责避免对同一个 `deliveryID` 重复执行 `textDocumentProxy.insertText(...)`，
/// 并把消费后的状态收口为短时确认反馈。
public struct KeyboardDeliveryConsumer: Equatable, Sendable {
    public private(set) var lastConsumedDeliveryID: UUID?

    public init(lastConsumedDeliveryID: UUID? = nil) {
        self.lastConsumedDeliveryID = lastConsumedDeliveryID
    }

    public struct ConsumptionResult: Equatable, Sendable {
        public let consumer: KeyboardDeliveryConsumer
        public let deliveryID: UUID?
        public let textToInsert: String?

        public var didConsume: Bool {
            deliveryID != nil && textToInsert != nil
        }
    }

    /// 检查给定快照是否包含新的可插入交付，并返回更新后的消费者副本（遵守宪法 I 不可变性）。
    public func evaluate(
        snapshot: KeyboardBridgeSnapshot,
        now: Date = Date(),
        maxAge: TimeInterval = KeyboardBridgeConstants.defaultDeliveryTTL
    ) -> ConsumptionResult {
        guard let pending = snapshot.pendingDelivery(
            lastConsumedDeliveryID: lastConsumedDeliveryID,
            now: now,
            maxAge: maxAge
        ) else {
            return ConsumptionResult(consumer: self, deliveryID: nil, textToInsert: nil)
        }
        return ConsumptionResult(
            consumer: KeyboardDeliveryConsumer(lastConsumedDeliveryID: pending.deliveryID),
            deliveryID: pending.deliveryID,
            textToInsert: pending.text
        )
    }
}
