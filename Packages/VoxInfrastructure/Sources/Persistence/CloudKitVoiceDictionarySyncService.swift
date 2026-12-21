import Foundation
import Synchronization
#if canImport(CloudKit)
import CloudKit
#endif
#if os(macOS)
import Security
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
    // Sendable: CKContainer & CKDatabase are thread-safe Apple system types; all stored properties are immutable.
    public static let defaultContainerIdentifier = "iCloud.com.leepepe.voxpocket"
    public static let recordType = "VoxDictionaryEntry"

    private let containerIdentifier: String
    private let databaseProvider: @Sendable () -> CKDatabase
    private let containerProvider: @Sendable () -> CKContainer
    private let entitlementCheck: @Sendable (String) -> Bool
    private let environmentProvider: @Sendable () -> [String: String]
    private let argumentsProvider: @Sendable () -> [String]

    public convenience init(containerIdentifier: String = CloudKitVoiceDictionaryTransport.defaultContainerIdentifier) {
        self.init(
            containerIdentifier: containerIdentifier,
            entitlementCheck: { identifier in
                Self.hasRuntimeCloudKitEntitlement(containerIdentifier: identifier)
            },
            environmentProvider: { ProcessInfo.processInfo.environment },
            argumentsProvider: { ProcessInfo.processInfo.arguments },
            containerProvider: { CKContainer(identifier: containerIdentifier) },
            databaseProvider: { CKContainer(identifier: containerIdentifier).privateCloudDatabase }
        )
    }

    init(
        containerIdentifier: String = CloudKitVoiceDictionaryTransport.defaultContainerIdentifier,
        entitlementCheck: @escaping @Sendable (String) -> Bool,
        environmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        argumentsProvider: @escaping @Sendable () -> [String] = { ProcessInfo.processInfo.arguments },
        containerProvider: @escaping @Sendable () -> CKContainer,
        databaseProvider: @escaping @Sendable () -> CKDatabase
    ) {
        self.containerIdentifier = containerIdentifier
        self.entitlementCheck = entitlementCheck
        self.environmentProvider = environmentProvider
        self.argumentsProvider = argumentsProvider
        self.containerProvider = containerProvider
        self.databaseProvider = databaseProvider
    }

    public func isAccountAvailable() async -> Bool {
        guard canAccessCloudKit() else { return false }
        do {
            let status = try await containerProvider().accountStatus()
            return status == .available
        } catch {
            return false
        }
    }

    public func fetchAllEntries() async throws -> [VoiceDictionaryEntry] {
        guard canAccessCloudKit() else { return [] }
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
        guard canAccessCloudKit(), !entries.isEmpty else { return }
        let database = databaseProvider()
        // 按每批 100 条执行冲突感知写入：先按 ID 拉取现有 server record 以携带 recordChangeTag，
        // 若服务器版本已更新于本地，跳过覆盖交由下次同步 LWW 合并；同时逐条检查 saveResults 绝不吞错。
        let batchSize = 100
        var offset = 0
        while offset < entries.count {
            let end = min(offset + batchSize, entries.count)
            let batchEntries = Array(entries[offset..<end])
            let recordIDs = batchEntries.map { CKRecord.ID(recordName: $0.id.uuidString) }
            let existingByID: [CKRecord.ID: CKRecord]
            do {
                let fetched = try await database.records(for: recordIDs)
                var map: [CKRecord.ID: CKRecord] = [:]
                for (recordID, result) in fetched {
                    if case .success(let record) = result {
                        map[recordID] = record
                    }
                }
                existingByID = map
            } catch {
                // 仅在网络/账号等顶层错误时向外抛错，绝不盲目用无 changeTag 的新记录覆盖远端。
                throw error
            }

            var recordsToSave: [CKRecord] = []
            for entry in batchEntries {
                let recordID = CKRecord.ID(recordName: entry.id.uuidString)
                if let existing = existingByID[recordID] {
                    if let remoteEntry = Self.decodeEntry(from: existing),
                       remoteEntry.updatedAt > entry.updatedAt {
                        // 远端版本较新，拒绝覆盖，交由 LWW 拉取合并保留远端真相。
                        continue
                    }
                    Self.apply(entry, to: existing)
                    recordsToSave.append(existing)
                } else {
                    recordsToSave.append(Self.encodeRecord(from: entry))
                }
            }

            if !recordsToSave.isEmpty {
                let modifyResult = try await database.modifyRecords(
                    saving: recordsToSave,
                    deleting: [],
                    savePolicy: .ifServerRecordUnchanged,
                    atomically: false
                )
                try Self.validateSaveResults(modifyResult.saveResults)
            }
            offset = end
        }
    }

    static func validateSaveResults(_ saveResults: [CKRecord.ID: Result<CKRecord, Error>]) throws {
        for (_, result) in saveResults {
            if case .failure(let error) = result {
                throw error
            }
        }
    }

    static func encodeRecord(from entry: VoiceDictionaryEntry) -> CKRecord {
        let recordID = CKRecord.ID(recordName: entry.id.uuidString)
        let record = CKRecord(recordType: recordType, recordID: recordID)
        apply(entry, to: record)
        return record
    }

    private static func apply(_ entry: VoiceDictionaryEntry, to record: CKRecord) {
        record["entryID"] = entry.id.uuidString as CKRecordValue
        record["kind"] = entry.kind.rawValue as CKRecordValue
        record["origin"] = entry.origin.rawValue as CKRecordValue
        record["source"] = entry.source as CKRecordValue
        record["replacement"] = entry.replacement as CKRecordValue
        record["aliases"] = entry.aliases as CKRecordValue
        record["occurrences"] = entry.occurrences as CKRecordValue
        record["updatedAt"] = entry.updatedAt as CKRecordValue
        record["isDeleted"] = (entry.isDeleted ? 1 : 0) as CKRecordValue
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

    /// 校验代码签名 Entitlements 字典值是否声明了目标 CloudKit 容器权限。
    public static func evaluateCloudKitEntitlements(
        servicesEntitlement: Any?,
        containersEntitlement: Any?,
        developmentContainersEntitlement: Any? = nil,
        containerIdentifier: String
    ) -> Bool {
        let trimmedContainer = containerIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContainer.isEmpty else { return false }

        let services = extractEntitlementStrings(from: servicesEntitlement)
        let hasCloudKitService = services.contains {
            $0 == "CloudKit" || $0 == "CloudDocuments" || $0 == "*"
        }
        guard hasCloudKitService else { return false }

        let containers = extractEntitlementStrings(from: containersEntitlement)
            + extractEntitlementStrings(from: developmentContainersEntitlement)
        return containers.contains(trimmedContainer) || containers.contains("*")
    }

    /// 检查当前宿主进程是否持有目标 CloudKit 容器签名权限，防止无签名或 ad-hoc 构建触发 `CKContainer` SIGTRAP。
    public static func hasRuntimeCloudKitEntitlement(
        containerIdentifier: String = CloudKitVoiceDictionaryTransport.defaultContainerIdentifier
    ) -> Bool {
        let trimmedContainer = containerIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContainer.isEmpty else { return false }
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let services = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.icloud-services" as CFString,
            nil
        )
        let containers = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.icloud-container-identifiers" as CFString,
            nil
        )
        let devContainers = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.icloud-container-development-container-identifiers" as CFString,
            nil
        )
        return evaluateCloudKitEntitlements(
            servicesEntitlement: services,
            containersEntitlement: containers,
            developmentContainersEntitlement: devContainers,
            containerIdentifier: trimmedContainer
        )
        #elseif targetEnvironment(simulator)
        return false
        #else
        guard Bundle.main.bundleIdentifier != nil,
              Bundle.main.bundleURL.pathExtension == "app" else {
            return false
        }
        return true
        #endif
    }

    private func canAccessCloudKit() -> Bool {
        guard !Self.isTestOrDisabledHost(
            environment: environmentProvider(),
            arguments: argumentsProvider()
        ) else {
            return false
        }
        return entitlementCheck(containerIdentifier)
    }

    private static func extractEntitlementStrings(from rawValue: Any?) -> [String] {
        if let strings = rawValue as? [String] {
            return strings
        }
        if let array = rawValue as? [Any] {
            return array.compactMap { $0 as? String }
        }
        if let single = rawValue as? String {
            return [single]
        }
        return []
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
        let canUseCloudKit = !CloudKitVoiceDictionaryTransport.isTestOrDisabledHost()
            && CloudKitVoiceDictionaryTransport.hasRuntimeCloudKitEntitlement()
        let transport: any VoiceDictionaryCloudSyncTransport = canUseCloudKit
            ? CloudKitVoiceDictionaryTransport()
            : NoopVoiceDictionaryCloudSyncTransport()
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
        // 先拉取远端最新快照执行 LWW 合并，仅回推严格较新的本地变更，防止陈旧设备覆盖他端新修改或删除 tombstone。
        await syncNow(syncEnabled: syncEnabled, includeAutoLearned: includeAutoLearned)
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
