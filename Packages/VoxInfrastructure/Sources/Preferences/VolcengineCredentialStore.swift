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

    /// 供设置页非敏感展示的掩码（如 `12•••89` 或 `••••`），绝不返回完整明文。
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
public protocol VolcengineCredentialStore: Sendable {
    func load() -> VolcengineCredentials?
    func save(_ credentials: VolcengineCredentials) throws
    func clear() throws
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

/// 设备本地 Apple Keychain 存储（宪法 V：`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，
/// 绝不开启 `kSecAttrSynchronizable`，绝不写入 `UserDefaults`/App Group/日志）。
///
/// 在 XCTest / UI_TESTING 环境下自动隔离为内存存储，避免弹出系统 Keychain 授权窗。
public final class KeychainVolcengineCredentialStore: VolcengineCredentialStore, Sendable {
    public static let defaultService = "com.leepepe.voxpocket.volcengine"
    private static let accountKey = "seed-asr-credentials"

    private struct StoredPayload: Codable, Sendable {
        let appID: String
        let accessToken: String
        let resourceID: String
        let endpoint: String
    }

    private let service: String
    private let fallbackStore: InMemoryVolcengineCredentialStore?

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
        if useInMemoryForTests && Self.isRunningUnderTests {
            self.fallbackStore = InMemoryVolcengineCredentialStore()
        } else {
            self.fallbackStore = nil
        }
    }

    public func load() -> VolcengineCredentials? {
        if let fallbackStore {
            return fallbackStore.load()
        }
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue as Any
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        guard let payload = try? JSONDecoder().decode(StoredPayload.self, from: data) else {
            return nil
        }
        let credentials = VolcengineCredentials(
            appID: payload.appID,
            accessToken: payload.accessToken,
            resourceID: payload.resourceID,
            endpoint: payload.endpoint
        )
        return credentials.isComplete ? credentials : nil
    }

    public func save(_ credentials: VolcengineCredentials) throws {
        try VolcengineCredentialValidation.validate(credentials)
        if let fallbackStore {
            try fallbackStore.save(credentials)
            return
        }
        let payload = StoredPayload(
            appID: credentials.appID,
            accessToken: credentials.accessToken,
            resourceID: credentials.resourceID,
            endpoint: credentials.endpoint
        )
        guard let encoded = try? JSONEncoder().encode(payload) else {
            throw VolcengineCredentialStoreError.storageFailure
        }
        // 先删除旧项再写入，确保 kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly 与非同步属性严格一致。
        let deleteStatus = SecItemDelete(baseQuery() as CFDictionary)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            throw VolcengineCredentialStoreError.storageFailure
        }
        var addQuery = baseQuery()
        addQuery[kSecValueData as String] = encoded
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw VolcengineCredentialStoreError.storageFailure
        }
    }

    public func clear() throws {
        if let fallbackStore {
            try fallbackStore.clear()
            return
        }
        let status = SecItemDelete(baseQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VolcengineCredentialStoreError.storageFailure
        }
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.accountKey,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any
        ]
    }
}
