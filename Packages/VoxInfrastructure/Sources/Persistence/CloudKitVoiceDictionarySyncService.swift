import Foundation
import Synchronization
#if canImport(CloudKit)
import CloudKit
#endif

/// CloudKit 私有库词表同步状态（仅含非敏感状态与数量，绝不含任何词条正文）。
public enum VoiceDictionarySyncStatus: Equatable, Sendable {
    case idle
    case syncOff
    case syncing
    case unavailable(reason: String)
    case synced(at: Date, entryCount: Int)
    case failed(code: String)

    public var displayText: String {
        switch self {
        case .idle:
            return "尚未同步"
        case .syncOff:
            return "已关闭 iCloud 同步（仅本机）"
        case .syncing:
            return "正在同步 iCloud…"
        case .unavailable(let reason):
            return reason
        case .synced(let date, let count):
            let formatted = Self.timeFormatter.string(from: date)
            return "已同步 \(count) 条 · \(formatted)"
        case .failed(let code):
            return "同步暂时不可用（\(code)），已保留本地词表"
        }
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}

/// 词表云同步传输层抽象（实现 100% 离线可测，避免单测触达真实 CloudKit）。
public protocol VoiceDictionaryCloudSyncTransport: Sendable {
    func isAccountAvailable() async -> Bool
    func fetchAllEntries() async throws -> [VoiceDictionaryEntry]
    func saveEntries(_ entries: [VoiceDictionaryEntry]) async throws
}

/// 离线/测试环境空实现：永不发起网络请求或系统弹窗。
public struct NoopVoiceDictionaryCloudSyncTransport: VoiceDictionaryCloudSyncTransport {
    public init() {}
    public func isAccountAvailable() async -> Bool { false }
    public func fetchAllEntries() async throws -> [VoiceDictionaryEntry] { [] }
    public func saveEntries(_ entries: [VoiceDictionaryEntry]) async throws {}
}

#if canImport(CloudKit)
/// CloudKit Private Database 传输实现（容器 `iCloud.com.leepepe.voxpocket`）。
///
/// 隐私边界（宪法 IV）：仅写入用户个人 Apple ID Private DB，绝不打印或上报任何词条正文。
public final class CloudKitVoiceDictionaryTransport: VoiceDictionaryCloudSyncTransport, @unchecked Sendable {
    // Sendable: CKContainer & CKDatabase are thread-safe Apple system types; containerIdentifier is immutable.
    public static let defaultContainerIdentifier = "iCloud.com.leepepe.voxpocket"
    public static let recordType = "VoxDictionaryEntry"

    private let containerIdentifier: String
    private let databaseProvider: @Sendable () -> CKDatabase
    private let containerProvider: @Sendable () -> CKContainer

    public init(containerIdentifier: String = CloudKitVoiceDictionaryTransport.defaultContainerIdentifier) {
        self.containerIdentifier = containerIdentifier
        self.containerProvider = { CKContainer(identifier: containerIdentifier) }
        self.databaseProvider = { CKContainer(identifier: containerIdentifier).privateCloudDatabase }
    }

    public func isAccountAvailable() async -> Bool {
        guard !Self.isTestOrDisabledHost() else { return false }
        do {
            let status = try await containerProvider().accountStatus()
            return status == .available
        } catch {
            return false
        }
    }

    public func fetchAllEntries() async throws -> [VoiceDictionaryEntry] {
        guard !Self.isTestOrDisabledHost() else { return [] }
        let database = databaseProvider()
        let query = CKQuery(recordType: Self.recordType, predicate: NSPredicate(value: true))
        var entries: [VoiceDictionaryEntry] = []
        var cursor: CKQueryOperation.Cursor?
        repeat {
            let result: (matchResults: [(CKRecord.ID, Result<CKRecord, Error>)], queryCursor: CKQueryOperation.Cursor?)
            if let activeCursor = cursor {
                result = try await database.records(continuingMatchFrom: activeCursor, resultsLimit: 200)
            } else {
                result = try await database.records(matching: query, resultsLimit: 200)
            }
            for (_, itemResult) in result.matchResults {
                if case .success(let record) = itemResult, let entry = Self.decodeEntry(from: record) {
                    entries.append(entry)
                }
            }
            cursor = result.queryCursor
        } while cursor != nil
        return entries
    }

    public func saveEntries(_ entries: [VoiceDictionaryEntry]) async throws {
        guard !Self.isTestOrDisabledHost(), !entries.isEmpty else { return }
        let database = databaseProvider()
        let records = entries.map(Self.encodeRecord(from:))
        // 按每批 100 条幂等写入（changedKeys），避免触发 CloudKit 单请求上限。
        let batchSize = 100
        var offset = 0
        while offset < records.count {
            let end = min(offset + batchSize, records.count)
            let batch = Array(records[offset..<end])
            _ = try await database.modifyRecords(saving: batch, deleting: [], savePolicy: .changedKeys, atomically: false)
            offset = end
        }
    }

    static func encodeRecord(from entry: VoiceDictionaryEntry) -> CKRecord {
        let recordID = CKRecord.ID(recordName: entry.id.uuidString)
        let record = CKRecord(recordType: recordType, recordID: recordID)
        record["entryID"] = entry.id.uuidString as CKRecordValue
        record["kind"] = entry.kind.rawValue as CKRecordValue
        record["origin"] = entry.origin.rawValue as CKRecordValue
        record["source"] = entry.source as CKRecordValue
        record["replacement"] = entry.replacement as CKRecordValue
        record["aliases"] = entry.aliases as CKRecordValue
        record["occurrences"] = entry.occurrences as CKRecordValue
        record["updatedAt"] = entry.updatedAt as CKRecordValue
        record["isDeleted"] = (entry.isDeleted ? 1 : 0) as CKRecordValue
        return record
    }

    static func decodeEntry(from record: CKRecord) -> VoiceDictionaryEntry? {
        let idString = (record["entryID"] as? String) ?? record.recordID.recordName
        guard let id = UUID(uuidString: idString),
              let source = record["source"] as? String else {
            return nil
        }
        let kind = (record["kind"] as? String).flatMap(VoiceDictionaryEntryKind.init(rawValue:)) ?? .correction
        let origin = (record["origin"] as? String).flatMap(VoiceDictionaryEntryOrigin.init(rawValue:)) ?? .autoLearned
        let replacement = (record["replacement"] as? String) ?? source
        let aliases = (record["aliases"] as? [String]) ?? []
        let occurrences = (record["occurrences"] as? Int) ?? 1
        let updatedAt = (record["updatedAt"] as? Date) ?? record.modificationDate ?? Date()
        let isDeletedFlag = (record["isDeleted"] as? Int) ?? ((record["isDeleted"] as? Bool) == true ? 1 : 0)
        return VoiceDictionaryEntry(
            id: id,
            kind: kind,
            origin: origin,
            source: source,
            replacement: replacement,
            aliases: aliases,
            occurrences: occurrences,
            updatedAt: updatedAt,
            isDeleted: isDeletedFlag != 0
        )
    }

    /// 在 XCTest / UI_TESTING 环境禁止触发真实 CloudKit 网络请求或系统弹窗。
    public static func isTestOrDisabledHost(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || environment["VOXPOCKET_UI_TEST_HOST"] == "1"
            || environment["VOX_DEMO_SEED"] == "1"
            || environment["VOXPOCKET_DISABLE_CLOUDKIT"] == "1" {
            return true
        }
        if arguments.contains("--vox-ui-test-host") || arguments.contains("-UI_TESTING") {
            return true
        }
        return false
    }
}
#endif

/// 词表跨端同步服务协议。
public protocol VoiceDictionarySyncServing: Sendable {
    func currentStatus() async -> VoiceDictionarySyncStatus
    @discardableResult
    func syncNow(syncEnabled: Bool, includeAutoLearned: Bool) async -> VoiceDictionarySyncStatus
    func pushLocalChanges(syncEnabled: Bool, includeAutoLearned: Bool) async -> VoiceDictionarySyncStatus
}

/// 基于 CloudKit Private DB 的 LWW 词表同步服务。
///
/// 失败时永不阻塞录音/润色/UI，仅更新非敏感状态码（绝不输出词条正文）。
public actor CloudKitVoiceDictionarySyncService: VoiceDictionarySyncServing {
    private let store: any VoiceDictionaryRepository
    private let transport: any VoiceDictionaryCloudSyncTransport
    private let nowProvider: @Sendable () -> Date
    private var status: VoiceDictionarySyncStatus = .idle

    public init(
        store: any VoiceDictionaryRepository,
        transport: any VoiceDictionaryCloudSyncTransport,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.store = store
        self.transport = transport
        self.nowProvider = nowProvider
    }

    public static func makeDefault(store: any VoiceDictionaryRepository) -> CloudKitVoiceDictionarySyncService {
        #if canImport(CloudKit)
        let transport: any VoiceDictionaryCloudSyncTransport = CloudKitVoiceDictionaryTransport.isTestOrDisabledHost()
            ? NoopVoiceDictionaryCloudSyncTransport()
            : CloudKitVoiceDictionaryTransport()
        #else
        let transport: any VoiceDictionaryCloudSyncTransport = NoopVoiceDictionaryCloudSyncTransport()
        #endif
        return CloudKitVoiceDictionarySyncService(store: store, transport: transport)
    }

    public func currentStatus() async -> VoiceDictionarySyncStatus {
        status
    }

    @discardableResult
    public func syncNow(syncEnabled: Bool, includeAutoLearned: Bool) async -> VoiceDictionarySyncStatus {
        guard syncEnabled else {
            status = .syncOff
            return status
        }
        guard await transport.isAccountAvailable() else {
            status = .unavailable(reason: "未登录 iCloud 或同步暂不可用，已使用本地词表")
            return status
        }
        status = .syncing
        do {
            let remoteAll = try await transport.fetchAllEntries()
            let remoteFiltered = includeAutoLearned ? remoteAll : remoteAll.filter { $0.origin == .manual }
            let toPush = await store.mergeRemoteEntries(remoteFiltered)
            let eligibleToPush = Self.filterForSync(toPush, includeAutoLearned: includeAutoLearned)
            if !eligibleToPush.isEmpty {
                try await transport.saveEntries(eligibleToPush)
            }
            let activeCount = await store.entries().count
            status = .synced(at: nowProvider(), entryCount: activeCount)
            return status
        } catch {
            status = .failed(code: Self.sanitizedErrorCode(from: error))
            return status
        }
    }

    @discardableResult
    public func pushLocalChanges(syncEnabled: Bool, includeAutoLearned: Bool) async -> VoiceDictionarySyncStatus {
        guard syncEnabled else {
            status = .syncOff
            return status
        }
        guard await transport.isAccountAvailable() else {
            status = .unavailable(reason: "未登录 iCloud，已保存在本地词表")
            return status
        }
        status = .syncing
        do {
            let allLocal = await store.allRecordsIncludingDeleted()
            let eligible = Self.filterForSync(allLocal, includeAutoLearned: includeAutoLearned)
            if !eligible.isEmpty {
                try await transport.saveEntries(eligible)
            }
            let activeCount = await store.entries().count
            status = .synced(at: nowProvider(), entryCount: activeCount)
            return status
        } catch {
            status = .failed(code: Self.sanitizedErrorCode(from: error))
            return status
        }
    }

    private static func filterForSync(
        _ entries: [VoiceDictionaryEntry],
        includeAutoLearned: Bool
    ) -> [VoiceDictionaryEntry] {
        entries.filter { entry in
            if entry.origin == .manual { return true }
            return includeAutoLearned && (entry.occurrences >= 2 || entry.isDeleted)
        }
    }

    private static func sanitizedErrorCode(from error: Error) -> String {
        #if canImport(CloudKit)
        if let ckError = error as? CKError {
            return "CK-\(ckError.code.rawValue)"
        }
        #endif
        let nsError = error as NSError
        return "ERR-\(nsError.code)"
    }
}
