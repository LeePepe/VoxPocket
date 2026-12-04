import Foundation
import Combine
import Synchronization
import CoreModels

public protocol VoiceCaptureRepository: AnyObject, Sendable {
    func fetchAll() async throws -> [VoiceCapture]
    func fetch(by id: UUID) async throws -> VoiceCapture?
    func save(_ capture: VoiceCapture) async throws
    func delete(by id: UUID) async throws
    func observe() -> AnyPublisher<[VoiceCapture], Never>
}

public protocol VoiceTodoRepository: AnyObject, Sendable {
    func fetchAll() async throws -> [VoiceTodo]
    func fetch(by id: UUID) async throws -> VoiceTodo?
    func save(_ todo: VoiceTodo) async throws
    func update(id: UUID, transform: @Sendable (VoiceTodo) -> VoiceTodo?) async throws -> VoiceTodo?
    func delete(by id: UUID) async throws
    func observe() -> AnyPublisher<[VoiceTodo], Never>
}

public extension VoiceTodoRepository {
    func update(id: UUID, transform: @Sendable (VoiceTodo) -> VoiceTodo?) async throws -> VoiceTodo? {
        guard let current = try await fetch(by: id), let updated = transform(current) else {
            return nil
        }
        try await save(updated)
        return updated
    }
}

public protocol CloudSyncTransport: Sendable {
    func saveCaptureMetadata(_ data: Data) async throws
    func saveTodoMetadata(_ data: Data) async throws
    func captureMetadata() async throws -> Data?
    func todoMetadata() async throws -> Data?
}

public actor InMemoryCloudSyncTransport: CloudSyncTransport {
    private var captureData: Data?
    private var todoData: Data?
    public init() {}
    public func saveCaptureMetadata(_ data: Data) async throws { captureData = data }
    public func saveTodoMetadata(_ data: Data) async throws { todoData = data }
    public func captureMetadata() async throws -> Data? { captureData }
    public func todoMetadata() async throws -> Data? { todoData }
}

public final class UbiquitousKeyValueCloudSyncTransport: CloudSyncTransport, Sendable {
    private let directoryURL: URL
    private let captureURL: URL
    private let todoURL: URL

    public init(directoryURL: URL? = nil, store: UserDefaults? = nil, useICloud: Bool = true) {
        let base = directoryURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("VoxPocket/SyncMetadata", isDirectory: true)
        self.directoryURL = base
        self.captureURL = base.appendingPathComponent("capture-sync-metadata.json")
        self.todoURL = base.appendingPathComponent("todo-sync-metadata.json")
    }

    public func saveCaptureMetadata(_ data: Data) async throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try data.write(to: captureURL, options: .atomic)
    }
    public func saveTodoMetadata(_ data: Data) async throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try data.write(to: todoURL, options: .atomic)
    }
    public func captureMetadata() async throws -> Data? { try? Data(contentsOf: captureURL) }
    public func todoMetadata() async throws -> Data? { try? Data(contentsOf: todoURL) }
}

private actor AsyncMutationSerializer {
    private var tail: Task<Void, Never>?

    func enqueue<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task<T, any Error> {
            _ = await previous?.value
            return try await operation()
        }
        tail = Task {
            _ = try? await task.value
        }
        return try await task.value
    }
}

public enum CleanSlatePersistenceError: Error, LocalizedError, Equatable, Sendable {
    case corruptedStoreProtected(backupURL: URL)

    public var errorDescription: String? {
        switch self {
        case .corruptedStoreProtected(let backupURL):
            "CleanSlate store is corrupted and could not be recovered (backed up to \(backupURL.lastPathComponent))"
        }
    }
}

private enum CleanSlateStoreRecovery {
    struct RecoveryOutcome<Element> {
        let elements: [Element]
        let isCorruptedUnreadable: Bool
        let corruptedBackupURL: URL?
    }

    static func loadElements<Element: Decodable>(
        from fileURL: URL?,
        decoder: JSONDecoder
    ) -> RecoveryOutcome<Element> {
        guard let fileURL,
              FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return RecoveryOutcome(elements: [], isCorruptedUnreadable: false, corruptedBackupURL: nil)
        }
        let trimmedString = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if data.isEmpty || trimmedString == "" {
            return RecoveryOutcome(elements: [], isCorruptedUnreadable: false, corruptedBackupURL: nil)
        }
        if let values = try? decoder.decode([Element].self, from: data) {
            return RecoveryOutcome(elements: values, isCorruptedUnreadable: false, corruptedBackupURL: nil)
        }

        let backupURL = backupCorruptedFile(at: fileURL, rawData: data)
        guard let jsonObject = try? JSONSerialization.jsonObject(with: data, options: []),
              let rawArray = jsonObject as? [Any] else {
            return RecoveryOutcome(elements: [], isCorruptedUnreadable: true, corruptedBackupURL: backupURL)
        }
        if rawArray.isEmpty {
            return RecoveryOutcome(elements: [], isCorruptedUnreadable: false, corruptedBackupURL: backupURL)
        }

        var recovered: [Element] = []
        recovered.reserveCapacity(rawArray.count)
        for item in rawArray {
            guard JSONSerialization.isValidJSONObject(item),
                  let itemData = try? JSONSerialization.data(withJSONObject: item, options: []),
                  let decoded = try? decoder.decode(Element.self, from: itemData) else {
                continue
            }
            recovered.append(decoded)
        }
        if recovered.isEmpty {
            return RecoveryOutcome(elements: [], isCorruptedUnreadable: true, corruptedBackupURL: backupURL)
        }
        return RecoveryOutcome(elements: recovered, isCorruptedUnreadable: false, corruptedBackupURL: backupURL)
    }

    private static func backupCorruptedFile(at fileURL: URL, rawData: Data) -> URL {
        let directory = fileURL.deletingLastPathComponent()
        let timestampMs = Int64(Date().timeIntervalSince1970 * 1000)
        var backupURL = directory.appendingPathComponent("\(fileURL.lastPathComponent).corrupted-\(timestampMs).json")
        var suffix = 1
        while FileManager.default.fileExists(atPath: backupURL.path) {
            backupURL = directory.appendingPathComponent("\(fileURL.lastPathComponent).corrupted-\(timestampMs)-\(suffix).json")
            suffix += 1
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? rawData.write(to: backupURL, options: .atomic)
        return backupURL
    }
}

private struct CaptureStoreState: Sendable {
    var values: [UUID: VoiceCapture] = [:]
    var isCorruptedUnreadable: Bool = false
    var corruptedBackupURL: URL?
}

private struct TodoStoreState: Sendable {
    var values: [UUID: VoiceTodo] = [:]
    var isCorruptedUnreadable: Bool = false
    var corruptedBackupURL: URL?
}

// SAFETY: Sendable: Combine CurrentValueSubject is bridged while mutable dictionary state, persistence, publication, and cloud writes are serialized by Mutex<CaptureStoreState> and AsyncMutationSerializer.
public final class DefaultVoiceCaptureRepository: VoiceCaptureRepository, @unchecked Sendable {
    private let state = Mutex(CaptureStoreState())
    private let cloudSerializer = AsyncMutationSerializer()
    private let subject = CurrentValueSubject<[VoiceCapture], Never>([])
    private let fileURL: URL?
    private let cloud: CloudSyncTransport?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directoryURL: URL? = nil, cloudSync: CloudSyncTransport? = nil) {
        self.fileURL = directoryURL?.appendingPathComponent("voice-captures.json")
        self.cloud = cloudSync
        load()
    }

    public var isCorruptedUnreadable: Bool {
        state.withLock { $0.isCorruptedUnreadable }
    }

    public var corruptedBackupURL: URL? {
        state.withLock { $0.corruptedBackupURL }
    }

    public func fetchAll() async throws -> [VoiceCapture] { state.withLock { sorted($0.values.values) } }
    public func fetch(by id: UUID) async throws -> VoiceCapture? { state.withLock { $0.values[id] } }
    public func save(_ capture: VoiceCapture) async throws {
        let (values, sanitizedData) = try state.withLock { state -> ([VoiceCapture], Data) in
            if state.isCorruptedUnreadable, let backupURL = state.corruptedBackupURL {
                throw CleanSlatePersistenceError.corruptedStoreProtected(backupURL: backupURL)
            }
            var updatedMap = state.values
            updatedMap[capture.id] = capture
            let values = sorted(updatedMap.values)
            try persist(values)
            state.values = updatedMap
            let data = try encoder.encode(values.map { $0.sanitizedForCloudSync() })
            return (values, data)
        }
        subject.send(values)
        try await flushLatestCloudMetadata(fallbackData: sanitizedData)
    }
    public func delete(by id: UUID) async throws {
        let (values, sanitizedData) = try state.withLock { state -> ([VoiceCapture], Data) in
            if state.isCorruptedUnreadable, let backupURL = state.corruptedBackupURL {
                throw CleanSlatePersistenceError.corruptedStoreProtected(backupURL: backupURL)
            }
            var updatedMap = state.values
            updatedMap.removeValue(forKey: id)
            let values = sorted(updatedMap.values)
            try persist(values)
            state.values = updatedMap
            let data = try encoder.encode(values.map { $0.sanitizedForCloudSync() })
            return (values, data)
        }
        subject.send(values)
        try await flushLatestCloudMetadata(fallbackData: sanitizedData)
    }
    public func observe() -> AnyPublisher<[VoiceCapture], Never> { subject.eraseToAnyPublisher() }

    private func flushLatestCloudMetadata(fallbackData: Data) async throws {
        guard let cloud else { return }
        try await cloudSerializer.enqueue { [self] in
            let currentData = state.withLock { state -> Data? in
                let all = sorted(state.values.values)
                return try? encoder.encode(all.map { $0.sanitizedForCloudSync() })
            } ?? fallbackData
            try await cloud.saveCaptureMetadata(currentData)
        }
    }

    private func sorted(_ values: Dictionary<UUID, VoiceCapture>.Values) -> [VoiceCapture] { values.sorted { $0.updatedAt > $1.updatedAt } }
    private func persist(_ values: [VoiceCapture]) throws { guard let fileURL else { return }; try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true); try encoder.encode(values).write(to: fileURL, options: .atomic) }
    private func load() {
        let outcome: CleanSlateStoreRecovery.RecoveryOutcome<VoiceCapture> = CleanSlateStoreRecovery.loadElements(
            from: fileURL,
            decoder: decoder
        )
        var deduplicated: [UUID: VoiceCapture] = [:]
        for item in outcome.elements {
            if let existing = deduplicated[item.id] {
                if item.updatedAt >= existing.updatedAt {
                    deduplicated[item.id] = item
                }
            } else {
                deduplicated[item.id] = item
            }
        }
        let sortedValues = sorted(deduplicated.values)
        state.withLock { state in
            state.values = deduplicated
            state.isCorruptedUnreadable = outcome.isCorruptedUnreadable
            state.corruptedBackupURL = outcome.corruptedBackupURL
        }
        subject.send(sortedValues)
    }
}

// SAFETY: Sendable: Combine CurrentValueSubject is bridged while mutable dictionary state, persistence, publication, and cloud writes are serialized by Mutex<TodoStoreState> and AsyncMutationSerializer.
public final class DefaultVoiceTodoRepository: VoiceTodoRepository, @unchecked Sendable {
    private let state = Mutex(TodoStoreState())
    private let cloudSerializer = AsyncMutationSerializer()
    private let subject = CurrentValueSubject<[VoiceTodo], Never>([])
    private let fileURL: URL?
    private let cloud: CloudSyncTransport?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directoryURL: URL? = nil, cloudSync: CloudSyncTransport? = nil) { self.fileURL = directoryURL?.appendingPathComponent("voice-todos.json"); self.cloud = cloudSync; load() }

    public var isCorruptedUnreadable: Bool {
        state.withLock { $0.isCorruptedUnreadable }
    }

    public var corruptedBackupURL: URL? {
        state.withLock { $0.corruptedBackupURL }
    }

    public func fetchAll() async throws -> [VoiceTodo] { state.withLock { $0.values.values.sorted { $0.updatedAt > $1.updatedAt } } }
    public func fetch(by id: UUID) async throws -> VoiceTodo? { state.withLock { $0.values[id] } }
    public func save(_ todo: VoiceTodo) async throws {
        let (values, sanitizedData) = try state.withLock { state -> ([VoiceTodo], Data) in
            if state.isCorruptedUnreadable, let backupURL = state.corruptedBackupURL {
                throw CleanSlatePersistenceError.corruptedStoreProtected(backupURL: backupURL)
            }
            var updatedMap = state.values
            updatedMap[todo.id] = todo
            let values = updatedMap.values.sorted { $0.updatedAt > $1.updatedAt }
            try persist(values)
            state.values = updatedMap
            let data = try encoder.encode(values.map { $0.sanitizedForCloudSync() })
            return (values, data)
        }
        subject.send(values)
        try await flushLatestCloudMetadata(fallbackData: sanitizedData)
    }
    public func update(id: UUID, transform: @Sendable (VoiceTodo) -> VoiceTodo?) async throws -> VoiceTodo? {
        let result = try state.withLock { state -> (updated: VoiceTodo, all: [VoiceTodo], sanitizedData: Data)? in
            if state.isCorruptedUnreadable, let backupURL = state.corruptedBackupURL {
                throw CleanSlatePersistenceError.corruptedStoreProtected(backupURL: backupURL)
            }
            guard let current = state.values[id], let updated = transform(current) else { return nil }
            var updatedMap = state.values
            updatedMap[id] = updated
            let all = updatedMap.values.sorted { $0.updatedAt > $1.updatedAt }
            try persist(all)
            state.values = updatedMap
            let data = try encoder.encode(all.map { $0.sanitizedForCloudSync() })
            return (updated, all, data)
        }
        guard let result else { return nil }
        subject.send(result.all)
        try await flushLatestCloudMetadata(fallbackData: result.sanitizedData)
        return result.updated
    }
    public func delete(by id: UUID) async throws {
        let (values, sanitizedData) = try state.withLock { state -> ([VoiceTodo], Data) in
            if state.isCorruptedUnreadable, let backupURL = state.corruptedBackupURL {
                throw CleanSlatePersistenceError.corruptedStoreProtected(backupURL: backupURL)
            }
            var updatedMap = state.values
            updatedMap.removeValue(forKey: id)
            let values = updatedMap.values.sorted { $0.updatedAt > $1.updatedAt }
            try persist(values)
            state.values = updatedMap
            let data = try encoder.encode(values.map { $0.sanitizedForCloudSync() })
            return (values, data)
        }
        subject.send(values)
        try await flushLatestCloudMetadata(fallbackData: sanitizedData)
    }
    public func observe() -> AnyPublisher<[VoiceTodo], Never> { subject.eraseToAnyPublisher() }
    private func flushLatestCloudMetadata(fallbackData: Data) async throws {
        guard let cloud else { return }
        try await cloudSerializer.enqueue { [self] in
            let currentData = state.withLock { state -> Data? in
                let all = state.values.values.sorted { $0.updatedAt > $1.updatedAt }
                return try? encoder.encode(all.map { $0.sanitizedForCloudSync() })
            } ?? fallbackData
            try await cloud.saveTodoMetadata(currentData)
        }
    }
    private func persist(_ values: [VoiceTodo]) throws { guard let fileURL else { return }; try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true); try encoder.encode(values).write(to: fileURL, options: .atomic) }
    private func load() {
        let outcome: CleanSlateStoreRecovery.RecoveryOutcome<VoiceTodo> = CleanSlateStoreRecovery.loadElements(
            from: fileURL,
            decoder: decoder
        )
        var deduplicated: [UUID: VoiceTodo] = [:]
        for item in outcome.elements {
            if let existing = deduplicated[item.id] {
                if item.updatedAt >= existing.updatedAt {
                    deduplicated[item.id] = item
                }
            } else {
                deduplicated[item.id] = item
            }
        }
        let sortedValues = deduplicated.values.sorted { $0.updatedAt > $1.updatedAt }
        state.withLock { state in
            state.values = deduplicated
            state.isCorruptedUnreadable = outcome.isCorruptedUnreadable
            state.corruptedBackupURL = outcome.corruptedBackupURL
        }
        subject.send(sortedValues)
    }
}
