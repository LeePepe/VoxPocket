import Foundation

/// 键盘语音录入会话的阶段状态。
public enum KeyboardBridgePhase: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case idle
    case listening
    case transcribing
    case refining
    case readyToInsert
    case error
}

/// 主 App -> 键盘扩展的共享状态快照（不可变值类型）。
public struct KeyboardBridgeSnapshot: Codable, Equatable, Hashable, Sendable {
    public let schemaVersion: Int
    public let sessionID: UUID
    public let phase: KeyboardBridgePhase
    public let audioBars: [Double]
    public let previewText: String?
    public let finalText: String?
    public let deliveryID: UUID?
    /// 最终文本交付的创建时间（独立于 `updatedAt` 与心跳，确保心跳刷新不会续期 TTL）。
    public let deliveryCreatedAt: Date?
    public let errorMessage: String?
    public let hostHeartbeatAt: Date?
    public let updatedAt: Date

    public init(
        schemaVersion: Int = KeyboardBridgeConstants.schemaVersion,
        sessionID: UUID = UUID(),
        phase: KeyboardBridgePhase = .idle,
        audioBars: [Double] = Self.zeroAudioBars,
        previewText: String? = nil,
        finalText: String? = nil,
        deliveryID: UUID? = nil,
        deliveryCreatedAt: Date? = nil,
        errorMessage: String? = nil,
        hostHeartbeatAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.sessionID = sessionID
        self.phase = phase
        self.audioBars = Self.normalizedAudioBars(audioBars)
        self.previewText = previewText
        self.finalText = finalText
        self.deliveryID = deliveryID
        self.deliveryCreatedAt = deliveryCreatedAt ?? (phase == .readyToInsert && deliveryID != nil ? updatedAt : nil)
        self.errorMessage = errorMessage
        self.hostHeartbeatAt = hostHeartbeatAt
        self.updatedAt = updatedAt
    }

    public static let zeroAudioBars: [Double] = Array(
        repeating: 0.0,
        count: KeyboardBridgeConstants.audioBarCount
    )

    public static func idle(
        sessionID: UUID = UUID(),
        hostHeartbeatAt: Date? = nil,
        updatedAt: Date = Date()
    ) -> KeyboardBridgeSnapshot {
        KeyboardBridgeSnapshot(
            sessionID: sessionID,
            phase: .idle,
            audioBars: zeroAudioBars,
            previewText: nil,
            finalText: nil,
            deliveryID: nil,
            deliveryCreatedAt: nil,
            errorMessage: nil,
            hostHeartbeatAt: hostHeartbeatAt,
            updatedAt: updatedAt
        )
    }

    /// 归一化 5 根波形柱到 `[0.0, 1.0]`。
    public static func normalizedAudioBars(_ raw: [Double]) -> [Double] {
        let count = KeyboardBridgeConstants.audioBarCount
        var result: [Double] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let value = index < raw.count ? raw[index] : 0.0
            if value.isNaN || value.isInfinite {
                result.append(0.0)
            } else {
                result.append(min(1.0, max(0.0, value)))
            }
        }
        return result
    }

    /// 由单个瞬时音频电平合成对称分布的 5 根波形柱。
    public static func audioBars(fromLevel level: Float) -> [Double] {
        let clamped = Double(min(1.0, max(0.0, level.isFinite ? level : 0)))
        let weights: [Double] = [0.48, 0.82, 1.0, 0.82, 0.48]
        return weights.map { min(1.0, max(0.0, clamped * $0)) }
    }

    /// 判断主 App 保活心跳是否在有效时间窗内。
    public func isHostHeartbeatFresh(
        now: Date = Date(),
        maxAge: TimeInterval = KeyboardBridgeConstants.defaultHeartbeatFreshnessWindow
    ) -> Bool {
        guard let hostHeartbeatAt else { return false }
        let age = now.timeIntervalSince(hostHeartbeatAt)
        return age >= -5.0 && age <= maxAge
    }

    /// 判断快照中是否包含任意敏感用户文本（`previewText` 或 `finalText`）。
    public var hasSensitiveText: Bool {
        let hasPreview = !(previewText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasFinal = !(finalText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasPreview || hasFinal
    }

    /// 判断当前 `readyToInsert` 交付是否已超过 TTL（基于不可续期的 `deliveryCreatedAt`）。
    public func isDeliveryExpired(
        now: Date = Date(),
        maxAge: TimeInterval = KeyboardBridgeConstants.defaultDeliveryTTL
    ) -> Bool {
        guard phase == .readyToInsert else { return false }
        let origin = deliveryCreatedAt ?? updatedAt
        return now.timeIntervalSince(origin) > maxAge
    }

    /// 判断快照中的任意敏感文本是否已过期或属于宿主异常退出遗留（覆盖 `readyToInsert`、`listening`、`transcribing`、`refining` 及任意携带敏感文本的阶段）。
    public func hasExpiredSensitiveContent(
        now: Date = Date(),
        deliveryMaxAge: TimeInterval = KeyboardBridgeConstants.defaultDeliveryTTL,
        previewMaxAge: TimeInterval = KeyboardBridgeConstants.defaultSensitivePreviewTTL
    ) -> Bool {
        guard hasSensitiveText else { return false }
        if phase == .readyToInsert {
            return isDeliveryExpired(now: now, maxAge: deliveryMaxAge)
        }
        return now.timeIntervalSince(updatedAt) > previewMaxAge
    }

    /// 判断是否存在可消费、未过期的最终文本交付。
    public func pendingDelivery(
        lastConsumedDeliveryID: UUID?,
        now: Date = Date(),
        maxAge: TimeInterval = KeyboardBridgeConstants.defaultDeliveryTTL
    ) -> (deliveryID: UUID, text: String)? {
        guard phase == .readyToInsert,
              let deliveryID,
              deliveryID != lastConsumedDeliveryID,
              let text = finalText,
              !text.isEmpty,
              !isDeliveryExpired(now: now, maxAge: maxAge) else {
            return nil
        }
        return (deliveryID, text)
    }

    /// 不可变更新副本：刷新心跳同时保留原有 `deliveryCreatedAt`（不延长待交付文本的 TTL）。
    public func withHostHeartbeat(_ heartbeatAt: Date, updatedAt: Date? = nil) -> KeyboardBridgeSnapshot {
        KeyboardBridgeSnapshot(
            schemaVersion: schemaVersion,
            sessionID: sessionID,
            phase: phase,
            audioBars: audioBars,
            previewText: previewText,
            finalText: finalText,
            deliveryID: deliveryID,
            deliveryCreatedAt: deliveryCreatedAt,
            errorMessage: errorMessage,
            hostHeartbeatAt: heartbeatAt,
            updatedAt: updatedAt ?? heartbeatAt
        )
    }

    /// 不可变更新副本：清理快照中所有敏感正文并回到 idle（适用于交付确认、TTL 过期或宿主崩溃恢复）。
    public func clearingSensitiveContent(
        preservingHeartbeat: Bool = true,
        now: Date = Date()
    ) -> KeyboardBridgeSnapshot {
        KeyboardBridgeSnapshot(
            schemaVersion: schemaVersion,
            sessionID: sessionID,
            phase: .idle,
            audioBars: Self.zeroAudioBars,
            previewText: nil,
            finalText: nil,
            deliveryID: nil,
            deliveryCreatedAt: nil,
            errorMessage: nil,
            hostHeartbeatAt: preservingHeartbeat ? hostHeartbeatAt : nil,
            updatedAt: now
        )
    }

    /// 不可变更新副本：确认交付消费或过期后清理敏感正文并回到 idle。
    public func clearingDelivery(
        preservingHeartbeat: Bool = true,
        now: Date = Date()
    ) -> KeyboardBridgeSnapshot {
        clearingSensitiveContent(preservingHeartbeat: preservingHeartbeat, now: now)
    }
}

/// 键盘扩展 -> 主 App 的控制指令类型。
public enum KeyboardBridgeCommandKind: Codable, Equatable, Hashable, Sendable {
    case ping
    case startRecording
    case stopRecording
    case cancelRecording
    case ackDelivery(deliveryID: UUID)
}

/// 键盘扩展 -> 主 App 的控制指令载荷（不可变值类型）。
public struct KeyboardBridgeCommand: Codable, Equatable, Hashable, Sendable {
    public let schemaVersion: Int
    public let id: UUID
    public let kind: KeyboardBridgeCommandKind
    public let sentAt: Date

    public init(
        schemaVersion: Int = KeyboardBridgeConstants.schemaVersion,
        id: UUID = UUID(),
        kind: KeyboardBridgeCommandKind,
        sentAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.kind = kind
        self.sentAt = sentAt
    }
}
