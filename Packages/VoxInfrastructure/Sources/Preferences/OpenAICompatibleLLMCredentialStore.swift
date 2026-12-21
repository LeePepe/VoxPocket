import Foundation
import Security
import Synchronization

/// 本地 / 自定义 OpenAI-compatible HTTP 网关配置来源（仅暴露非敏感来源标识）。
public enum OpenAICompatibleLLMCredentialSource: String, Codable, Equatable, Sendable {
    case none
    case environment
    case keychain
    case privateFile

    public var displayName: String {
        switch self {
        case .none: return "未配置"
        case .environment: return "已配置（来自环境变量）"
        case .keychain: return "已配置（来自设置 / Keychain）"
        case .privateFile: return "已配置（来自私密配置）"
        }
    }
}

/// 本地 / 自定义 OpenAI-compatible LLM 网关配置与可选 API Key 快照。
///
/// 遵循宪法 V 凭据红线：`description`、`debugDescription`、`customMirror` 严格脱敏，
/// 绝不在日志、错误或遥测中输出 `apiKey` 明文（也不在摘要中回显完整凭据）。
public struct OpenAICompatibleLLMCredentials: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let baseURL: String
    public let model: String
    /// 可选 API Key（如连接本机 Ollama / LM Studio 可留空）。
    public let apiKey: String

    public init(baseURL: String, model: String, apiKey: String = "") {
        self.baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var hasAPIKey: Bool {
        !apiKey.isEmpty
    }

    public var parsedBaseURL: URL? {
        Self.validatedBaseURL(baseURL)
    }

    public var isLoopbackEndpoint: Bool {
        guard let url = parsedBaseURL else { return false }
        return Self.isLoopbackURL(url)
    }

    public var isComplete: Bool {
        parsedBaseURL != nil
            && Self.isValidModelIdentifier(model)
            && Self.isValidOptionalAPIKey(apiKey)
    }

    public var maskedAPIKey: String {
        VolcengineCredentials.mask(apiKey)
    }

    public static func isLoopbackURL(_ url: URL) -> Bool {
        guard let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty else {
            return false
        }
        return host == "localhost"
            || host == "127.0.0.1"
            || host == "::1"
            || host == "[::1]"
    }

    /// 安全策略与 `VoxKit` `OpenAICompatibleLLMConfig` 保持一致：
    /// - 仅允许 `https://`（任意合法主机）或本机 loopback `http://`（`localhost`、`127.0.0.1`、`::1`）；
    /// - 拒绝公网明文 `http://`、嵌入用户名/密码、换行符、query 或 fragment。
    public static func validatedBaseURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else {
            return nil
        }
        if scheme == "https" {
            return url
        }
        if scheme == "http", isLoopbackURL(url) {
            return url
        }
        return nil
    }

    public static func isValidBaseURL(_ raw: String) -> Bool {
        validatedBaseURL(raw) != nil
    }

    public static func isValidModelIdentifier(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed.count <= 256
            && !trimmed.contains("\n")
            && !trimmed.contains("\r")
    }

    public static func isValidOptionalAPIKey(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty
            || (trimmed.count <= 8192
                && !trimmed.contains("\n")
                && !trimmed.contains("\r"))
    }

    public var description: String {
        "OpenAICompatibleLLMCredentials(configured: \(isComplete), isLoopback: \(isLoopbackEndpoint), hasAPIKey: \(hasAPIKey))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "configured": isComplete,
            "isLoopback": isLoopbackEndpoint,
            "hasAPIKey": hasAPIKey
        ])
    }
}

public enum OpenAICompatibleLLMCredentialStoreError: String, Error, Sendable, LocalizedError, Equatable {
    case invalidBaseURL
    case invalidModel
    case invalidAPIKey
    case storageFailure

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "Base URL 无效：仅允许 https:// 地址或本机 http://127.0.0.1 / http://localhost / http://[::1] 地址（不可含账号密码或参数）。"
        case .invalidModel:
            return "请填写有效的 Model 名称（如 qwen3:4b，不可包含换行符）。"
        case .invalidAPIKey:
            return "API Key 格式无效（不可包含换行符且长度不超过 8192）。"
        case .storageFailure:
            return "无法访问设备本地 Keychain，请重试。"
        }
    }
}

/// 本地 / 自定义 OpenAI-compatible 网关配置与可选 API Key 存储协议。
///
/// - `load()` 返回内存快照（绝不在主线程阻塞系统 Keychain I/O）；
/// - `loadAsync()` / `saveAsync(_:)` / `clearAsync()` 在后台串行队列完成持久化读写并刷新缓存。
public protocol OpenAICompatibleLLMCredentialStore: Sendable {
    func load() -> OpenAICompatibleLLMCredentials?
    func save(_ credentials: OpenAICompatibleLLMCredentials) throws
    func clear() throws
    func loadAsync() async -> OpenAICompatibleLLMCredentials?
    func saveAsync(_ credentials: OpenAICompatibleLLMCredentials) async throws
    func clearAsync() async throws
}

public extension OpenAICompatibleLLMCredentialStore {
    func loadAsync() async -> OpenAICompatibleLLMCredentials? {
        await Task.detached(priority: .userInitiated) {
            self.load()
        }.value
    }

    func saveAsync(_ credentials: OpenAICompatibleLLMCredentials) async throws {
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

/// 内存存储（供单元测试、SwiftUI Preview 与 XCTest/UI_TESTING 零弹窗隔离使用）。
public final class InMemoryOpenAICompatibleLLMCredentialStore: OpenAICompatibleLLMCredentialStore, Sendable {
    private let state: Mutex<OpenAICompatibleLLMCredentials?>

    public init(initial: OpenAICompatibleLLMCredentials? = nil) {
        self.state = Mutex(initial)
    }

    public func load() -> OpenAICompatibleLLMCredentials? {
        state.withLock { $0 }
    }

    public func save(_ credentials: OpenAICompatibleLLMCredentials) throws {
        try OpenAICompatibleLLMCredentialValidation.validate(credentials)
        state.withLock { $0 = credentials }
    }

    public func clear() throws {
        state.withLock { $0 = nil }
    }
}

enum OpenAICompatibleLLMCredentialValidation {
    static func validate(_ credentials: OpenAICompatibleLLMCredentials) throws {
        guard OpenAICompatibleLLMCredentials.isValidBaseURL(credentials.baseURL) else {
            throw OpenAICompatibleLLMCredentialStoreError.invalidBaseURL
        }
        guard OpenAICompatibleLLMCredentials.isValidModelIdentifier(credentials.model) else {
            throw OpenAICompatibleLLMCredentialStoreError.invalidModel
        }
        guard OpenAICompatibleLLMCredentials.isValidOptionalAPIKey(credentials.apiKey) else {
            throw OpenAICompatibleLLMCredentialStoreError.invalidAPIKey
        }
    }
}

private final class OpenAICompatibleKeychainSerializer: Sendable {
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
/// 复用 PR #205 严格 FIFO 串行后台调度 + 原地 `SecItemUpdate` + XCTest/UI_TESTING 内存隔离范式。
public final class KeychainOpenAICompatibleLLMCredentialStore: OpenAICompatibleLLMCredentialStore, Sendable {
    public static let defaultService = "com.leepepe.voxpocket.openai-compatible-llm"
    private static let accountKey = "gateway-credentials"

    private struct StoredPayload: Codable, Sendable {
        let baseURL: String
        let model: String
        let apiKey: String
    }

    private struct CacheState: Sendable {
        var isLoaded: Bool = false
        var credentials: OpenAICompatibleLLMCredentials? = nil
    }

    private let service: String
    private let fallbackStore: InMemoryOpenAICompatibleLLMCredentialStore?
    private let backend: any KeychainItemBackend
    private let cache = Mutex(CacheState())
    private let serializer: OpenAICompatibleKeychainSerializer

    public init(
        service: String = KeychainOpenAICompatibleLLMCredentialStore.defaultService,
        useInMemoryForTests: Bool = true
    ) {
        self.service = service
        self.backend = SystemKeychainItemBackend()
        self.serializer = OpenAICompatibleKeychainSerializer(label: "com.leepepe.voxpocket.keychain.\(service)")
        if useInMemoryForTests && KeychainVolcengineCredentialStore.isRunningUnderTests {
            self.fallbackStore = InMemoryOpenAICompatibleLLMCredentialStore()
        } else {
            self.fallbackStore = nil
        }
    }

    init(
        service: String = KeychainOpenAICompatibleLLMCredentialStore.defaultService,
        backend: any KeychainItemBackend
    ) {
        self.service = service
        self.backend = backend
        self.serializer = OpenAICompatibleKeychainSerializer(label: "com.leepepe.voxpocket.keychain.\(service)")
        self.fallbackStore = nil
    }

    /// 返回当前已缓存的凭据快照（主线程零阻塞）；非主线程首次调用时按需在串行队列读取 Keychain 并写入缓存。
    public func load() -> OpenAICompatibleLLMCredentials? {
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

    public func loadAsync() async -> OpenAICompatibleLLMCredentials? {
        if let fallbackStore {
            return fallbackStore.load()
        }
        return await serializer.performNonThrowing { [self] in
            self.readFromBackendAndCache()
        }
    }

    public func save(_ credentials: OpenAICompatibleLLMCredentials) throws {
        try OpenAICompatibleLLMCredentialValidation.validate(credentials)
        if let fallbackStore {
            try fallbackStore.save(credentials)
            return
        }
        try serializer.performSync {
            try self.writeToBackendAndCache(credentials)
        }
    }

    public func saveAsync(_ credentials: OpenAICompatibleLLMCredentials) async throws {
        try OpenAICompatibleLLMCredentialValidation.validate(credentials)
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

    private func readFromBackendAndCache() -> OpenAICompatibleLLMCredentials? {
        let result = backend.copyMatching(service: service, account: Self.accountKey)
        let decoded: OpenAICompatibleLLMCredentials?
        if result.status == errSecSuccess,
           let data = result.data,
           let payload = try? JSONDecoder().decode(StoredPayload.self, from: data) {
            let credentials = OpenAICompatibleLLMCredentials(
                baseURL: payload.baseURL,
                model: payload.model,
                apiKey: payload.apiKey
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

    private func writeToBackendAndCache(_ credentials: OpenAICompatibleLLMCredentials) throws {
        let payload = StoredPayload(
            baseURL: credentials.baseURL,
            model: credentials.model,
            apiKey: credentials.apiKey
        )
        guard let encoded = try? JSONEncoder().encode(payload) else {
            throw OpenAICompatibleLLMCredentialStoreError.storageFailure
        }
        // 优先原地更新已有条目，绝不先删后增；若更新失败，既有配置与凭据完整保留。
        let updateStatus = backend.update(service: service, account: Self.accountKey, data: encoded)
        switch updateStatus {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            let addStatus = backend.add(service: service, account: Self.accountKey, data: encoded)
            if addStatus == errSecDuplicateItem {
                let retryUpdateStatus = backend.update(service: service, account: Self.accountKey, data: encoded)
                guard retryUpdateStatus == errSecSuccess else {
                    throw OpenAICompatibleLLMCredentialStoreError.storageFailure
                }
            } else if addStatus != errSecSuccess {
                throw OpenAICompatibleLLMCredentialStoreError.storageFailure
            }
        default:
            throw OpenAICompatibleLLMCredentialStoreError.storageFailure
        }
        cache.withLock {
            $0.isLoaded = true
            $0.credentials = credentials
        }
    }

    private func deleteFromBackendAndCache() throws {
        let status = backend.delete(service: service, account: Self.accountKey)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw OpenAICompatibleLLMCredentialStoreError.storageFailure
        }
        cache.withLock {
            $0.isLoaded = true
            $0.credentials = nil
        }
    }
}
