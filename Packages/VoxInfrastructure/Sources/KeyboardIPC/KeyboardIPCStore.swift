import Foundation

/// App Group 共享目录的异步串行存储（`actor` 隔离，彻底杜绝主线程同步磁盘 I/O，遵守宪法 III）。
///
/// 设计要点：
/// 1. **可靠指令队列**：每条 `KeyboardBridgeCommand` 按独立文件 `commands/<timestamp_us>-<uuid>.json` 原子写入，
///    消费端按 FIFO 顺序读取并按 `command.id` 精确确认删除（`acknowledgeCommand(id:)`），
///    杜绝并发覆盖单槽位或读后无条件删除误删未读 `stopRecording` / `cancelRecording` 指令。
/// 2. **全阶段敏感文本过期与恢复清理**：对任意携带 `previewText` 或 `finalText` 的快照
///    （包括 `listening`、`transcribing`、`refining`、`readyToInsert`）实施有界 TTL 清理，
///    并支持主 App 重启时的启动恢复清理，防止异常终止后敏感文本长期滞留磁盘（宪法 IV）。
/// 3. 支持注入临时目录 URL 以实现零真实 App Group 依赖的单元测试。
public actor KeyboardIPCStore {
    public nonisolated let directoryURL: URL?
    private var enqueueSequence: UInt64 = 0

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

    public nonisolated var commandsDirectoryURL: URL? {
        directoryURL?.appendingPathComponent(KeyboardBridgeConstants.commandsDirectoryName, isDirectory: true)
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

    // MARK: - Queued Commands (Per-Command Files + Ack by Command ID)

    /// 将指令原子入队到独立文件，绝不覆盖尚未消费的其它指令。
    @discardableResult
    public func enqueueCommand(_ command: KeyboardBridgeCommand) -> Bool {
        guard let commandsDirectoryURL else { return false }
        let fileURL = commandsDirectoryURL.appendingPathComponent(
            commandFileName(for: command),
            isDirectory: false
        )
        let wrote = writeAtomically(command, to: fileURL)
        if wrote {
            trimCommandQueueIfNeeded(in: commandsDirectoryURL)
        }
        return wrote
    }

    /// 按入队时间（微秒精度 + 进程内单调序号）升序读取所有待处理指令（损坏或非法 schema 的文件会被自动清理，不影响其它有效指令）。
    public func readPendingCommands() -> [KeyboardBridgeCommand] {
        guard let commandsDirectoryURL else { return [] }
        let entries = listCommandFilesSorted(in: commandsDirectoryURL)
        var commands: [KeyboardBridgeCommand] = []
        commands.reserveCapacity(entries.count)
        for fileURL in entries {
            guard let decoded: KeyboardBridgeCommand = readJSON(from: fileURL),
                  decoded.schemaVersion == KeyboardBridgeConstants.schemaVersion else {
                try? FileManager.default.removeItem(at: fileURL)
                continue
            }
            commands.append(decoded)
        }
        return commands
    }

    /// 按指令 ID 精确确认并删除该条已处理指令；绝不影响期间新入队的其它指令。
    @discardableResult
    public func acknowledgeCommand(id: UUID) -> Bool {
        guard let commandsDirectoryURL else { return false }
        let suffix = "-\(id.uuidString).json"
        let entries = listCommandFilesSorted(in: commandsDirectoryURL)
        var removed = false
        for fileURL in entries where fileURL.lastPathComponent.hasSuffix(suffix) {
            if (try? FileManager.default.removeItem(at: fileURL)) != nil {
                removed = true
            }
        }
        return removed
    }

    /// 清除超过最大保留时长的陈旧指令，防止崩溃后历史指令在队列中堆积。
    @discardableResult
    public func purgeExpiredCommandsIfNeeded(
        now: Date = Date(),
        maxAge: TimeInterval = KeyboardBridgeConstants.defaultDeliveryTTL
    ) -> Int {
        guard let commandsDirectoryURL else { return 0 }
        var removedCount = 0
        for fileURL in listCommandFilesSorted(in: commandsDirectoryURL) {
            guard let decoded: KeyboardBridgeCommand = readJSON(from: fileURL),
                  decoded.schemaVersion == KeyboardBridgeConstants.schemaVersion else {
                if (try? FileManager.default.removeItem(at: fileURL)) != nil {
                    removedCount += 1
                }
                continue
            }
            if now.timeIntervalSince(decoded.sentAt) > maxAge {
                if (try? FileManager.default.removeItem(at: fileURL)) != nil {
                    removedCount += 1
                }
            }
        }
        return removedCount
    }

    /// 清空指令队列（仅用于显式重置或测试清理）。
    public func clearAllCommands() {
        guard let commandsDirectoryURL else { return }
        for fileURL in listCommandFilesSorted(in: commandsDirectoryURL) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// 清除所有共享临时文件。
    public func clearAll() {
        clearSnapshot()
        clearAllCommands()
    }

    // MARK: - Bounded Sensitive Text Expiry & Recovery Purge

    /// 清理快照中已过期的敏感文本：覆盖 `readyToInsert`（按 `deliveryCreatedAt` + `deliveryMaxAge`）
    /// 以及 `listening` / `transcribing` / `refining` 等任何携带 `previewText`/`finalText` 的阶段（按 `updatedAt` + `previewMaxAge`）。
    ///
    /// 若 `recoverAbandonedActiveSession == true`（主 App 启动恢复），则不论是否到期，
    /// 立即清除上次进程残留的 `listening`/`transcribing`/`refining` 活跃态及敏感预览文本。
    @discardableResult
    public func purgeExpiredSensitiveContentIfNeeded(
        now: Date = Date(),
        deliveryMaxAge: TimeInterval = KeyboardBridgeConstants.defaultDeliveryTTL,
        previewMaxAge: TimeInterval = KeyboardBridgeConstants.defaultSensitivePreviewTTL,
        recoverAbandonedActiveSession: Bool = false
    ) -> Bool {
        guard let snapshot = readSnapshot() else { return false }

        let shouldRecoverActivePhase: Bool = {
            guard recoverAbandonedActiveSession else { return false }
            switch snapshot.phase {
            case .listening, .transcribing, .refining:
                return true
            case .idle, .readyToInsert, .error:
                return false
            }
        }()

        let shouldPurgeExpired = snapshot.hasExpiredSensitiveContent(
            now: now,
            deliveryMaxAge: deliveryMaxAge,
            previewMaxAge: previewMaxAge
        )

        guard shouldRecoverActivePhase || shouldPurgeExpired else {
            return false
        }

        let preserveHeartbeat = !shouldRecoverActivePhase && snapshot.isHostHeartbeatFresh(now: now)
        return writeSnapshot(
            snapshot.clearingSensitiveContent(preservingHeartbeat: preserveHeartbeat, now: now)
        )
    }

    // MARK: - Helpers

    private func commandFileName(for command: KeyboardBridgeCommand) -> String {
        enqueueSequence &+= 1
        let micros = max(0, Int64((command.sentAt.timeIntervalSince1970 * 1_000_000).rounded()))
        let paddedMicros = String(format: "%020lld", micros)
        let paddedSeq = String(format: "%08llu", enqueueSequence)
        return "\(paddedMicros)-\(paddedSeq)-\(command.id.uuidString).json"
    }

    private func listCommandFilesSorted(in directoryURL: URL) -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return items
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func trimCommandQueueIfNeeded(in directoryURL: URL) {
        let entries = listCommandFilesSorted(in: directoryURL)
        let overflow = entries.count - KeyboardBridgeConstants.maxQueuedCommands
        guard overflow > 0 else { return }
        for staleURL in entries.prefix(overflow) {
            try? FileManager.default.removeItem(at: staleURL)
        }
    }

    private func writeAtomically<T: Encodable>(_ value: T, to fileURL: URL) -> Bool {
        do {
            let parent = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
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
            decoder.dateDecodingStrategy = .secondsSince1970
            return try decoder.decode(T.self, from: data)
        } catch {
            return nil
        }
    }
}
