import Foundation

/// App Group 共享目录的异步串行存储（`actor` 隔离，彻底杜绝主线程同步磁盘 I/O，遵守宪法 III）。
///
/// 支持注入临时目录 URL 以实现零真实 App Group 依赖的单元测试。
public actor KeyboardIPCStore {
    public nonisolated let directoryURL: URL?

    public init(directoryURL: URL?) {
        self.directoryURL = directoryURL
    }

    /// 指向真实 App Group 容器下的 `KeyboardBridge` 目录。
    public static func appGroupStore(
        identifier: String = KeyboardBridgeConstants.appGroupIdentifier,
        fileManager: FileManager = .default
    ) -> KeyboardIPCStore {
        let baseURL = fileManager
            .containerURL(forSecurityApplicationGroupIdentifier: identifier)?
            .appendingPathComponent(KeyboardBridgeConstants.bridgeDirectoryName, isDirectory: true)
        return KeyboardIPCStore(directoryURL: baseURL)
    }

    public nonisolated var isAvailable: Bool {
        directoryURL != nil
    }

    public nonisolated var snapshotURL: URL? {
        directoryURL?.appendingPathComponent(KeyboardBridgeConstants.snapshotFileName, isDirectory: false)
    }

    public nonisolated var commandURL: URL? {
        directoryURL?.appendingPathComponent(KeyboardBridgeConstants.commandFileName, isDirectory: false)
    }

    // MARK: - Snapshot

    @discardableResult
    public func writeSnapshot(_ snapshot: KeyboardBridgeSnapshot) -> Bool {
        guard let snapshotURL else { return false }
        return writeAtomically(snapshot, to: snapshotURL)
    }

    public func readSnapshot() -> KeyboardBridgeSnapshot? {
        guard let snapshotURL,
              let decoded: KeyboardBridgeSnapshot = readJSON(from: snapshotURL),
              decoded.schemaVersion == KeyboardBridgeConstants.schemaVersion else {
            return nil
        }
        return KeyboardBridgeSnapshot(
            schemaVersion: decoded.schemaVersion,
            sessionID: decoded.sessionID,
            phase: decoded.phase,
            audioBars: decoded.audioBars,
            previewText: decoded.previewText,
            finalText: decoded.finalText,
            deliveryID: decoded.deliveryID,
            deliveryCreatedAt: decoded.deliveryCreatedAt,
            errorMessage: decoded.errorMessage,
            hostHeartbeatAt: decoded.hostHeartbeatAt,
            updatedAt: decoded.updatedAt
        )
    }

    public func clearSnapshot() {
        guard let snapshotURL else { return }
        try? FileManager.default.removeItem(at: snapshotURL)
    }

    // MARK: - Command

    @discardableResult
    public func writeCommand(_ command: KeyboardBridgeCommand) -> Bool {
        guard let commandURL else { return false }
        return writeAtomically(command, to: commandURL)
    }

    public func readCommand() -> KeyboardBridgeCommand? {
        guard let commandURL,
              let decoded: KeyboardBridgeCommand = readJSON(from: commandURL),
              decoded.schemaVersion == KeyboardBridgeConstants.schemaVersion else {
            return nil
        }
        return decoded
    }

    public func clearCommand() {
        guard let commandURL else { return }
        try? FileManager.default.removeItem(at: commandURL)
    }

    /// 清除所有共享临时文件。
    public func clearAll() {
        clearSnapshot()
        clearCommand()
    }

    /// 清理已过期的 `readyToInsert` 文本快照，避免敏感正文滞留共享沙箱。
    @discardableResult
    public func purgeExpiredDeliveryIfNeeded(
        now: Date = Date(),
        maxAge: TimeInterval = KeyboardBridgeConstants.defaultDeliveryTTL
    ) -> Bool {
        guard let snapshot = readSnapshot(),
              snapshot.isDeliveryExpired(now: now, maxAge: maxAge) else {
            return false
        }
        return writeSnapshot(snapshot.clearingDelivery(preservingHeartbeat: true, now: now))
    }

    // MARK: - Helpers

    private func writeAtomically<T: Encodable>(_ value: T, to fileURL: URL) -> Bool {
        do {
            let parent = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(value)
            try data.write(to: fileURL, options: [.atomic])
            return true
        } catch {
            return false
        }
    }

    private func readJSON<T: Decodable>(from fileURL: URL) -> T? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            guard !data.isEmpty, data.count <= 512 * 1024 else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(T.self, from: data)
        } catch {
            return nil
        }
    }
}
