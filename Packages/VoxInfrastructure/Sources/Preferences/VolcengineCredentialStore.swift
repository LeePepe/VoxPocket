import Foundation
import Security
import Synchronization

/// 豆包 / 火山引擎 Seed-ASR 凭据来源（仅暴露非敏感来源标识）。
public enum VolcengineCredentialSource: String, Codable, Equatable, Sendable {
    case none
    case environment
    case keychain
    case privateFile

    public var displayName: String {
        switch self {
        case .none: return "未配置"
        case .environment: return "已配置（来自环境变量）"
        case .keychain: return "已配置（来自 Keychain）"
        case .privateFile: return "已配置（来自私密配置）"
        }
    }
}

/// 豆包 / 火山引擎 Seed-ASR 凭据快照。
///
/// 遵循宪法 V 凭据红线：`description`、`debugDescription`、`customMirror` 严格脱敏，
/// 绝不在日志、错误或遥测中输出 `appID` 或 `accessToken` 明文。
public struct VolcengineCredentials: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public static let defaultResourceID = "volc.bigasr.sauc.duration"
    public static let defaultEndpoint = "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async"

    public let appID: String
    public let accessToken: String
    public let resourceID: String
    public let endpoint: String

    public init(
        appID: String,
        accessToken: String,
        resourceID: String = "",
        endpoint: String = ""
    ) {
        self.appID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.accessToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        self.resourceID = resourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isComplete: Bool {
        !appID.isEmpty && !accessToken.isEmpty
    }

    public var effectiveResourceID: String {
        resourceID.isEmpty ? Self.defaultResourceID : resourceID
    }

    public var effectiveEndpoint: String {
        endpoint.isEmpty ? Self.defaultEndpoint : endpoint
    }

    /// 供设置页非敏感展示的掩码（如 `12••••90` 或 `••••`），绝不返回完整明文。
    public var maskedAppID: String {
        Self.mask(appID)
    }

    public var maskedAccessToken: String {
        Self.mask(accessToken)
    }

    public static func mask(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.count > 4 else { return "••••" }
        let prefix = trimmed.prefix(2)
        let suffix = trimmed.suffix(2)
        return "\(prefix)••••\(suffix)"
    }

    public static func isValidCredentialValue(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed.count <= 8192
            && !trimmed.contains("\n")
            && !trimmed.contains("\r")
    }

    public static func isValidResourceID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || (trimmed.count <= 256
                && !trimmed.contains("\n")
                && !trimmed.contains("\r")
                && trimmed.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$", options: .regularExpression) != nil)
    }

    public static func isValidEndpoint(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        guard !trimmed.contains("\n"), !trimmed.contains("\r"),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "wss" || scheme == "https",
              url.host?.isEmpty == false,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else {
            return false
        }
        return true
    }

    public var description: String {
        "VolcengineCredentials(configured: \(isComplete), customResourceID: \(!resourceID.isEmpty), customEndpoint: \(!endpoint.isEmpty))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "configured": isComplete,
            "customResourceID": !resourceID.isEmpty,
            "customEndpoint": !endpoint.isEmpty
        ])
    }
}

public enum VolcengineCredentialStoreError: String, Error, Sendable, LocalizedError, Equatable {
    case invalidCredentials
    case invalidResourceID
    case invalidEndpoint
    case storageFailure

    public var errorDescription: String? {
        switch self {
        case .invalidCredentials:
            return "请填写有效的 App ID 与 Access Token（不可包含换行符）。"
        case .invalidResourceID:
            return "Resource ID 格式无效，仅支持字母、数字、点、横线和下划线。"
        case .invalidEndpoint:
            return "Endpoint 格式无效，需为不含参数和凭据的 wss:// 或 https:// 地址。"
        case .storageFailure:
            return "无法访问设备本地 Keychain，请重试。"
        }
    }
}

/// 豆包 / 火山引擎凭据存储协议（协议解耦，测试使用内存实现，零系统 Keychain 弹窗）。
///
/// - `load()` 返回内存快照（绝不在主线程阻塞系统 Keychain I/O）；
/// - `loadAsync()` / `saveAsync(_:)` / `clearAsync()` 在后台执行器完成持久化读写并刷新内存快照。
public protocol VolcengineCredentialStore: Sendable {
    func load() -> VolcengineCredentials?
    func save(_ credentials: VolcengineCredentials) throws
    func clear() throws
    func loadAsync() async -> VolcengineCredentials?
    func saveAsync(_ credentials: VolcengineCredentials) async throws
    func clearAsync() async throws
}

public extension VolcengineCredentialStore {
    func loadAsync() async -> VolcengineCredentials? {
        await Task.detached(priority: .userInitiated) {
            self.load()
        }.value
    }

    func saveAsync(_ credentials: VolcengineCredentials) async throws {
        try await Task.detached(priority: .userInitiated) {
            try self.save(credentials)
        }.value
    }

    func clearAsync() async throws {
        try await Task.detached(priority: .userInitiated) {
            try self.clear()
        }.value
    }
}

/// 内存凭据存储（供单元测试、SwiftUI Preview 与 XCTest/UI_TESTING 零弹窗兜底使用）。
public final class InMemoryVolcengineCredentialStore: VolcengineCredentialStore, Sendable {
    private let state: Mutex<VolcengineCredentials?>

    public init(initial: VolcengineCredentials? = nil) {
        self.state = Mutex(initial)
    }

    public func load() -> VolcengineCredentials? {
        state.withLock { $0 }
    }

    public func save(_ credentials: VolcengineCredentials) throws {
        try VolcengineCredentialValidation.validate(credentials)
        state.withLock { $0 = credentials }
    }

    public func clear() throws {
        state.withLock { $0 = nil }
    }
}

enum VolcengineCredentialValidation {
    static func validate(_ credentials: VolcengineCredentials) throws {
        guard VolcengineCredentials.isValidCredentialValue(credentials.appID),
              VolcengineCredentials.isValidCredentialValue(credentials.accessToken) else {
            throw VolcengineCredentialStoreError.invalidCredentials
        }
        guard VolcengineCredentials.isValidResourceID(credentials.resourceID) else {
            throw VolcengineCredentialStoreError.invalidResourceID
        }
        guard VolcengineCredentials.isValidEndpoint(credentials.endpoint) else {
            throw VolcengineCredentialStoreError.invalidEndpoint
        }
    }
}

/// 可测试的 Security Keychain 底层接口抽象（生产实现直连 `SecItem*`，单测可注入内存替身验证原地更新与失败保留）。
protocol KeychainItemBackend: Sendable {
    func copyMatching(service: String, account: String) -> (status: OSStatus, data: Data?)
    func update(service: String, account: String, data: Data) -> OSStatus
    func add(service: String, account: String, data: Data) -> OSStatus
    func delete(service: String, account: String) -> OSStatus
}

struct SystemKeychainItemBackend: KeychainItemBackend {
    func copyMatching(service: String, account: String) -> (status: OSStatus, data: Data?) {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func update(service: String, account: String, data: Data) -> OSStatus {
        let query = baseQuery(service: service, account: account)
        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        return SecItemUpdate(query as CFDictionary, attributesToUpdate as CFDictionary)
    }

    func add(service: String, account: String, data: Data) -> OSStatus {
        var query = baseQuery(service: service, account: account)
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(query as CFDictionary, nil)
    }

    func delete(service: String, account: String) -> OSStatus {
        SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
    }

    private func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
    }
}

/// 严格 FIFO 串行后台调度器（基于串行 `DispatchQueue`，杜绝 actor reentrancy 导致的
/// save/clear/load 乱序执行或旧快照回写缓存）。
private final class KeychainOperationSerializer: Sendable {
    private let queue: DispatchQueue

    init(label: String) {
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func performNonThrowing<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    func performSync<T>(_ work: () throws -> T) rethrows -> T {
        try queue.sync(execute: work)
    }
}

/// 设备本地 Apple Keychain 存储（宪法 V：`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，
/// 绝不开启 `kSecAttrSynchronizable`，绝不写入 `UserDefaults`/App Group/日志）。
///
/// - 遵循宪法 III 主线程无阻塞红线：`load()` 在主线程上只读 `Mutex` 缓存快照，不触发同步 `SecItem*` 调用；
///   所有真实 Keychain 读写通过 `loadAsync()` / `saveAsync(_:)` / `clearAsync()` 在后台串行执行；
/// - 更新凭据优先使用 `SecItemUpdate` 原地原子更新，仅在不存在时 `SecItemAdd`，绝不先删后增，
///   更新失败时原有凭据完整保留；
/// - 在 XCTest / UI_TESTING 环境下自动隔离为内存存储，避免弹出系统 Keychain 授权窗。
public final class KeychainVolcengineCredentialStore: VolcengineCredentialStore, Sendable {
    public static let defaultService = "com.leepepe.voxpocket.volcengine"
    private static let accountKey = "seed-asr-credentials"

    private struct StoredPayload: Codable, Sendable {
        let appID: String
        let accessToken: String
        let resourceID: String
        let endpoint: String
    }

    private struct CacheState: Sendable {
        var isLoaded: Bool = false
        var credentials: VolcengineCredentials? = nil
    }

    private let service: String
    private let fallbackStore: InMemoryVolcengineCredentialStore?
    private let backend: any KeychainItemBackend
    private let cache = Mutex(CacheState())
    private let serializer: KeychainOperationSerializer

    public static var isRunningUnderTests: Bool {
        if NSClassFromString("XCTestCase") != nil {
            return true
        }
        return isRunningUnderTests(
            environment: ProcessInfo.processInfo.environment,
            arguments: ProcessInfo.processInfo.arguments,
            processName: ProcessInfo.processInfo.processName
        )
    }

    public static func isRunningUnderTests(
        environment: [String: String],
        arguments: [String],
        processName: String = ""
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || environment["VOXPOCKET_UI_TEST_HOST"] == "1"
            || environment["UI_TESTING"] == "1"
            || arguments.contains("--vox-ui-test-host")
            || arguments.contains("--ui-testing")
            || processName == "xctest"
            || processName.contains("swiftpm-testing-helper")
            || arguments.contains(where: { $0.hasSuffix(".xctest") || $0.contains("swiftpm-testing-helper") }) {
            return true
        }
        return false
    }

    public init(
        service: String = KeychainVolcengineCredentialStore.defaultService,
        useInMemoryForTests: Bool = true
    ) {
        self.service = service
        self.backend = SystemKeychainItemBackend()
        self.serializer = KeychainOperationSerializer(label: "com.leepepe.voxpocket.keychain.\(service)")
        if useInMemoryForTests && Self.isRunningUnderTests {
            self.fallbackStore = InMemoryVolcengineCredentialStore()
        } else {
            self.fallbackStore = nil
        }
    }

    init(
        service: String = KeychainVolcengineCredentialStore.defaultService,
        backend: any KeychainItemBackend
    ) {
        self.service = service
        self.backend = backend
        self.serializer = KeychainOperationSerializer(label: "com.leepepe.voxpocket.keychain.\(service)")
        self.fallbackStore = nil
    }

    /// 返回当前已缓存的凭据快照（主线程零阻塞）；非主线程首次调用时按需在串行队列读取 Keychain 并写入缓存。
    public func load() -> VolcengineCredentials? {
        if let fallbackStore {
            return fallbackStore.load()
        }
        let snapshot = cache.withLock { $0 }
        if snapshot.isLoaded {
            return snapshot.credentials
        }
        if Thread.isMainThread {
            return nil
        }
        return serializer.performSync {
            self.readFromBackendAndCache()
        }
    }

    public func loadAsync() async -> VolcengineCredentials? {
        if let fallbackStore {
            return fallbackStore.load()
        }
        return await serializer.performNonThrowing { [self] in
            self.readFromBackendAndCache()
        }
    }

    public func save(_ credentials: VolcengineCredentials) throws {
        try VolcengineCredentialValidation.validate(credentials)
        if let fallbackStore {
            try fallbackStore.save(credentials)
            return
        }
        try serializer.performSync {
            try self.writeToBackendAndCache(credentials)
        }
    }

    public func saveAsync(_ credentials: VolcengineCredentials) async throws {
        try VolcengineCredentialValidation.validate(credentials)
        if let fallbackStore {
            try fallbackStore.save(credentials)
            return
        }
        try await serializer.perform { [self] in
            try self.writeToBackendAndCache(credentials)
        }
    }

    public func clear() throws {
        if let fallbackStore {
            try fallbackStore.clear()
            return
        }
        try serializer.performSync {
            try self.deleteFromBackendAndCache()
        }
    }

    public func clearAsync() async throws {
        if let fallbackStore {
            try fallbackStore.clear()
            return
        }
        try await serializer.perform { [self] in
            try self.deleteFromBackendAndCache()
        }
    }

    private func readFromBackendAndCache() -> VolcengineCredentials? {
        let result = backend.copyMatching(service: service, account: Self.accountKey)
        let decoded: VolcengineCredentials?
        if result.status == errSecSuccess,
           let data = result.data,
           let payload = try? JSONDecoder().decode(StoredPayload.self, from: data) {
            let credentials = VolcengineCredentials(
                appID: payload.appID,
                accessToken: payload.accessToken,
                resourceID: payload.resourceID,
                endpoint: payload.endpoint
            )
            decoded = credentials.isComplete ? credentials : nil
        } else {
            decoded = nil
        }
        cache.withLock {
            $0.isLoaded = true
            $0.credentials = decoded
        }
        return decoded
    }

    private func writeToBackendAndCache(_ credentials: VolcengineCredentials) throws {
        let payload = StoredPayload(
            appID: credentials.appID,
            accessToken: credentials.accessToken,
            resourceID: credentials.resourceID,
            endpoint: credentials.endpoint
        )
        guard let encoded = try? JSONEncoder().encode(payload) else {
            throw VolcengineCredentialStoreError.storageFailure
        }
        // 优先原地更新已有条目，绝不先删后增；若更新失败，既有凭据完整保留。
        let updateStatus = backend.update(service: service, account: Self.accountKey, data: encoded)
        switch updateStatus {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            let addStatus = backend.add(service: service, account: Self.accountKey, data: encoded)
            if addStatus == errSecDuplicateItem {
                // 并发写入竞争时再尝试一次原地更新，依然绝不删除既有项。
                let retryUpdateStatus = backend.update(service: service, account: Self.accountKey, data: encoded)
                guard retryUpdateStatus == errSecSuccess else {
                    throw VolcengineCredentialStoreError.storageFailure
                }
            } else if addStatus != errSecSuccess {
                throw VolcengineCredentialStoreError.storageFailure
            }
        default:
            throw VolcengineCredentialStoreError.storageFailure
        }
        cache.withLock {
            $0.isLoaded = true
            $0.credentials = credentials
        }
    }

    private func deleteFromBackendAndCache() throws {
        let status = backend.delete(service: service, account: Self.accountKey)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VolcengineCredentialStoreError.storageFailure
        }
        cache.withLock {
            $0.isLoaded = true
            $0.credentials = nil
        }
    }
}
