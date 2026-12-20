import Foundation
import Security
import Synchronization
import XCTest
@testable import Preferences

final class PrivateModelConfigurationTests: XCTestCase {
    private let fixture: [String: String] = [
        "endpoint": "https://example.invalid", "apiKey": "test-config-key",
        "transcriptionDeployment": "fixture-asr", "refinementDeployment": "fixture-llm"
    ]

    func testMissingFileKeepsEnvironmentUnchanged() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let environment = ["AZURE_API_KEY": "test-env-key", "PATH": "/fixture"]
        let result = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: environment)
        XCTAssertFalse(result.loadedPrivateFile)
        XCTAssertEqual(result.environmentValues, environment)
    }

    func testOptionalRealtimeDeploymentIsBackwardCompatibleAndEnvironmentOverrides() async throws {
        let old = try PrivateModelConfiguration.decode(encoded(fixture)).environmentDefaults()
        XCTAssertNil(old["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"])
        var fields = fixture
        fields["realtimeTranscriptionDeployment"] = "fixture-live"
        let url = try makeFile(data: encoded(fields))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let defaults = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: [:])
        XCTAssertEqual(defaults.environmentValues["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"], "fixture-live")
        let overrides = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: [
            "AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT": "override-live"
        ])
        XCTAssertEqual(overrides.environmentValues["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"], "override-live")
        for invalid in ["", "../bad", "bad\n", String(repeating: "a", count: 129)] {
            fields["realtimeTranscriptionDeployment"] = invalid
            let config = try PrivateModelConfiguration.decode(encoded(fields))
            XCTAssertThrowsError(try config.environmentDefaults())
        }
    }

    func testDualRealtimeDeploymentsMapToDedicatedEnvironmentKeysAndAllowOverrides() async throws {
        var fields = fixture
        fields["gptRealtimeTranscriptionDeployment"] = "fixture-gpt-live"
        fields["maiRealtimeTranscriptionDeployment"] = "fixture-mai-live"
        let config = try PrivateModelConfiguration.decode(encoded(fields))
        let defaults = try config.environmentDefaults()
        XCTAssertEqual(defaults["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"], "fixture-gpt-live")
        XCTAssertEqual(defaults["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"], "fixture-mai-live")
        let url = try makeFile(data: encoded(fields))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let result = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: [
            "AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT": "fixture-gpt-override",
            "AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT": "fixture-mai-override"
        ])
        XCTAssertEqual(result.environmentValues["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"], "fixture-gpt-override")
        XCTAssertEqual(result.environmentValues["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"], "fixture-mai-override")
    }

    func testInvalidDualRealtimeDeploymentsAreRejected() throws {
        for field in ["gptRealtimeTranscriptionDeployment", "maiRealtimeTranscriptionDeployment"] {
            var fields = fixture
            fields[field] = "../invalid"
            let config = try PrivateModelConfiguration.decode(encoded(fields))
            XCTAssertThrowsError(try config.environmentDefaults()) { error in
                XCTAssertEqual(error as? PrivateModelConfigurationError, .invalidFields)
            }
        }
    }

    func testValidFileWorksWithoutEnvironmentAndIsExcludedFromBackup() async throws {
        let url = try makeFile(data: encoded(fixture))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let result = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: [:])
        XCTAssertTrue(result.loadedPrivateFile)
        XCTAssertEqual(result.environmentValues["AZURE_OPENAI_ENDPOINT"], "https://example.invalid")
        XCTAssertEqual(result.environmentValues["whisperkey"], "test-config-key")
        XCTAssertEqual(result.environmentValues["kimikey"], "test-config-key")
        XCTAssertEqual(result.environmentValues["AZURE_TRANSCRIPTION_DEPLOYMENT"], "fixture-asr")
        XCTAssertEqual(result.environmentValues["AZURE_FOUNDRY_MODEL"], "fixture-llm")
        XCTAssertFalse(String(describing: result).contains("test-config-key"))
        XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testEnvironmentAndLegacyAliasesOverrideFileWithoutGlobalMutation() async throws {
        let url = try makeFile(data: encoded(fixture))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = ProcessInfo.processInfo.environment
        let environment = ["AZURE_API_KEY": "test-shared", "whisperkey": "test-audio", "kimikey": "  ", "VOX_AZURE_FOUNDRY_API_KEY": "test-text", "AZURE_FOUNDRY_MODEL": "override-llm"]
        let result = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: environment)
        XCTAssertEqual(result.environmentValues["AZURE_API_KEY"], "test-shared")
        XCTAssertEqual(result.environmentValues["whisperkey"], "test-audio")
        XCTAssertEqual(result.environmentValues["kimikey"], "test-text")
        XCTAssertEqual(result.environmentValues["AZURE_FOUNDRY_MODEL"], "override-llm")
        XCTAssertEqual(ProcessInfo.processInfo.environment, before)
    }

    func testUnsafePermissionsRejected() async throws {
        let url = try makeFile(data: encoded(fixture), mode: 0o644)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        await expectFailure(url, .unsafeFile)
    }

    func testSymbolicLinkRejected() async throws {
        let url = try makeFile(data: encoded(fixture))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let link = url.deletingLastPathComponent().appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        await expectFailure(link, .unreadable)
    }

    func testMalformedJSONDoesNotLeakBody() async throws {
        let url = try makeFile(data: Data("PRIVATE_SECRET_INVALID_JSON".utf8))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        await expectFailure(url, .invalidJSON)
    }

    func testOversizedFileRejected() async throws {
        let url = try makeFile(data: Data(repeating: 65, count: 65_537))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        await expectFailure(url, .oversized)
    }

    func testInvalidEndpointsAndKeysAndDeploymentsAreRejected() throws {
        let invalid: [(String, String)] = [
            ("endpoint", "http://example.invalid"), ("endpoint", "https://user:password@example.invalid"),
            ("endpoint", "https://example.invalid/path"), ("endpoint", "https://example.invalid?q=1"),
            ("endpoint", "https://example.invalid#secret"), ("apiKey", "  "), ("apiKey", "key\nheader"),
            ("transcriptionDeployment", "../escape"), ("refinementDeployment", "bad\n"),
            ("refinementDeployment", String(repeating: "a", count: 129))
        ]
        for (field, value) in invalid {
            var fields = fixture
            fields[field] = value
            let configuration = try PrivateModelConfiguration.decode(encoded(fields))
            XCTAssertThrowsError(try configuration.environmentDefaults()) { error in
                XCTAssertEqual(error as? PrivateModelConfigurationError, .invalidFields)
            }
        }
    }

    func testNonRegularFileIsRejected() async throws {
        let url = try makeFile(data: encoded(fixture))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        await expectFailure(url.deletingLastPathComponent(), .unsafeFile)
    }

    func testVolcengineOnlyPrivateConfigDecodesWithoutAzureAndAllowsEnvironmentOverride() async throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "volcengine": [
                "appID": "fixture-app-id-123456",
                "accessToken": "fixture-secret-token-abcdef",
                "resourceID": "volc.bigasr.sauc.duration",
                "endpoint": "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async"
            ]
        ])
        let url = try makeFile(data: data)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let defaults = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: [:])
        XCTAssertTrue(defaults.loadedPrivateFile)
        XCTAssertNil(defaults.environmentValues["AZURE_OPENAI_ENDPOINT"])
        XCTAssertEqual(defaults.environmentValues["VOLCENGINE_APP_ID"], "fixture-app-id-123456")
        XCTAssertEqual(defaults.environmentValues["VOLCENGINE_ACCESS_TOKEN"], "fixture-secret-token-abcdef")
        XCTAssertEqual(defaults.environmentValues["VOLCENGINE_RESOURCE_ID"], "volc.bigasr.sauc.duration")
        XCTAssertEqual(defaults.environmentValues["VOLCENGINE_SAUC_ENDPOINT"], "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async")
        XCTAssertEqual(defaults.privateFileEnvironmentValues["VOLCENGINE_APP_ID"], "fixture-app-id-123456")
        XCTAssertFalse(String(describing: defaults).contains("fixture-secret-token-abcdef"))

        let overridden = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: [
            "VOLCENGINE_APP_ID": "env-app-id",
            "VOLCENGINE_ACCESS_TOKEN": "env-token"
        ])
        XCTAssertEqual(overridden.environmentValues["VOLCENGINE_APP_ID"], "env-app-id")
        XCTAssertEqual(overridden.environmentValues["VOLCENGINE_ACCESS_TOKEN"], "env-token")
        XCTAssertEqual(overridden.privateFileEnvironmentValues["VOLCENGINE_APP_ID"], "fixture-app-id-123456")
    }

    func testDualAzureAndVolcenginePrivateConfigDecodesTogether() async throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "azure": fixture,
            "volcengine": [
                "appID": "fixture-app-id",
                "accessToken": "fixture-token"
            ]
        ])
        let url = try makeFile(data: data)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let result = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: [:])
        XCTAssertEqual(result.environmentValues["AZURE_OPENAI_ENDPOINT"], "https://example.invalid")
        XCTAssertEqual(result.environmentValues["VOLCENGINE_APP_ID"], "fixture-app-id")
        XCTAssertEqual(result.environmentValues["VOLCENGINE_ACCESS_TOKEN"], "fixture-token")
        XCTAssertNil(result.environmentValues["VOLCENGINE_RESOURCE_ID"])
        XCTAssertNil(result.environmentValues["VOLCENGINE_SAUC_ENDPOINT"])
    }

    func testEmptyOrInvalidVolcengineFieldsAreRejected() throws {
        let empty = try PrivateModelConfiguration.decode(Data("{}".utf8))
        XCTAssertThrowsError(try empty.environmentDefaults()) { error in
            XCTAssertEqual(error as? PrivateModelConfigurationError, .invalidFields)
        }
        let invalidPayloads: [[String: Any]] = [
            ["volcengine": ["appID": "  ", "accessToken": "fixture-token"]],
            ["volcengine": ["appID": "fixture-app", "accessToken": "bad\ntoken"]],
            ["volcengine": ["appID": "fixture-app", "accessToken": "fixture-token", "resourceID": "../bad"]],
            ["volcengine": ["appID": "fixture-app", "accessToken": "fixture-token", "endpoint": "ws://insecure.invalid"]],
            ["volcengine": ["appID": "fixture-app", "accessToken": "fixture-token", "endpoint": "wss://openspeech.example.invalid?secret=1"]]
        ]
        for payload in invalidPayloads {
            let data = try JSONSerialization.data(withJSONObject: payload)
            let config = try PrivateModelConfiguration.decode(data)
            XCTAssertThrowsError(try config.environmentDefaults()) { error in
                XCTAssertEqual(error as? PrivateModelConfigurationError, .invalidFields)
            }
        }
    }

    func testVolcengineCredentialStoreSaveUpdateClearMaskingAndTestIsolation() throws {
        XCTAssertTrue(KeychainVolcengineCredentialStore.isRunningUnderTests)
        // 在 XCTest 下自动使用内存隔离实现，绝不触发系统 Keychain 弹窗。
        let store = KeychainVolcengineCredentialStore(service: "com.leepepe.voxpocket.test.\(UUID().uuidString)")
        XCTAssertNil(store.load())

        let initial = VolcengineCredentials(
            appID: "1234567890",
            accessToken: "super-secret-volc-token-9988",
            resourceID: "volc.bigasr.sauc.duration",
            endpoint: "wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async"
        )
        try store.save(initial)
        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded, initial)
        XCTAssertEqual(loaded.maskedAppID, "12••••90")
        XCTAssertEqual(loaded.maskedAccessToken, "su••••88")
        XCTAssertFalse(String(describing: loaded).contains("1234567890"))
        XCTAssertFalse(String(describing: loaded).contains("super-secret-volc-token-9988"))
        XCTAssertFalse(String(reflecting: loaded).contains("super-secret-volc-token-9988"))

        let updated = VolcengineCredentials(appID: "9876543210", accessToken: "updated-token-1122")
        try store.save(updated)
        let reloaded = try XCTUnwrap(store.load())
        XCTAssertEqual(reloaded.appID, "9876543210")
        XCTAssertEqual(reloaded.effectiveResourceID, VolcengineCredentials.defaultResourceID)
        XCTAssertEqual(reloaded.effectiveEndpoint, VolcengineCredentials.defaultEndpoint)

        try store.clear()
        XCTAssertNil(store.load())

        XCTAssertThrowsError(try store.save(VolcengineCredentials(appID: "", accessToken: "tok"))) { error in
            XCTAssertEqual(error as? VolcengineCredentialStoreError, .invalidCredentials)
        }
        XCTAssertThrowsError(try store.save(VolcengineCredentials(appID: "app", accessToken: "tok", resourceID: "bad/id"))) { error in
            XCTAssertEqual(error as? VolcengineCredentialStoreError, .invalidResourceID)
        }
        XCTAssertThrowsError(try store.save(VolcengineCredentials(appID: "app", accessToken: "tok", endpoint: "http://bad.invalid"))) { error in
            XCTAssertEqual(error as? VolcengineCredentialStoreError, .invalidEndpoint)
        }
    }

    func testKeychainSaveUsesInPlaceUpdatePreservingCredentialsOnFailureAndOffMainThread() async throws {
        let backend = FakeKeychainItemBackend()
        let store = KeychainVolcengineCredentialStore(
            service: "com.leepepe.voxpocket.fake-backend",
            backend: backend
        )

        // 首次保存：update 返回 errSecItemNotFound -> 走 add，不调用 delete
        let first = VolcengineCredentials(appID: "1111222233", accessToken: "first-secret-token")
        try await store.saveAsync(first)
        XCTAssertEqual(backend.deleteCount, 0)
        XCTAssertEqual(backend.addCount, 1)
        XCTAssertTrue(backend.allCallsOffMainThread)
        let loadedFirst = await store.loadAsync()
        XCTAssertEqual(loadedFirst, first)

        // 更新失败时：不调用 delete，且原有凭据完整保留在 Keychain 与内存快照中
        backend.setFailNextUpdate(true)
        let second = VolcengineCredentials(appID: "9999888877", accessToken: "second-secret-token")
        do {
            try await store.saveAsync(second)
            XCTFail("Expected storageFailure when update fails")
        } catch let error as VolcengineCredentialStoreError {
            XCTAssertEqual(error, .storageFailure)
        }
        XCTAssertEqual(backend.deleteCount, 0)
        XCTAssertEqual(store.load(), first)
        let afterFailedUpdate = await store.loadAsync()
        XCTAssertEqual(afterFailedUpdate, first)

        // 更新恢复后：原地 update 成功，依然不调用 delete
        backend.setFailNextUpdate(false)
        try await store.saveAsync(second)
        XCTAssertEqual(backend.deleteCount, 0)
        XCTAssertEqual(backend.addCount, 1)
        XCTAssertEqual(store.load(), second)
        let afterSuccessUpdate = await store.loadAsync()
        XCTAssertEqual(afterSuccessUpdate, second)
        XCTAssertTrue(backend.allCallsOffMainThread)

        // 显式 clear 才调用 delete
        try await store.clearAsync()
        XCTAssertEqual(backend.deleteCount, 1)
        XCTAssertNil(store.load())
        let afterClear = await store.loadAsync()
        XCTAssertNil(afterClear)
        XCTAssertTrue(backend.allCallsOffMainThread)
    }

    @MainActor
    func testKeychainLoadOnMainThreadNeverInvokesBlockingBackend() {
        let backend = FakeKeychainItemBackend()
        let store = KeychainVolcengineCredentialStore(
            service: "com.leepepe.voxpocket.fake-main-thread",
            backend: backend
        )
        XCTAssertNil(store.load())
        XCTAssertEqual(backend.copyMatchingCount, 0)
    }

    private func expectFailure(_ url: URL, _ expected: PrivateModelConfigurationError) async {
        do {
            _ = try await DefaultPrivateModelConfigurationLoader(fileURL: url).load(environment: [:])
            XCTFail("Expected a safe configuration error")
        } catch {
            XCTAssertEqual(error as? PrivateModelConfigurationError, expected)
            XCTAssertFalse(error.localizedDescription.contains("PRIVATE_SECRET"))
        }
    }

    private func encoded(_ fields: [String: String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["azure": fields])
    }

    private func makeFile(data: Data, mode: Int = 0o600) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("fixture.json")
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }
}

private final class FakeKeychainItemBackend: KeychainItemBackend, Sendable {
    private struct State: Sendable {
        var stored: Data?
        var failNextUpdate: Bool = false
        var copyMatchingCount: Int = 0
        var addCount: Int = 0
        var updateCount: Int = 0
        var deleteCount: Int = 0
        var allCallsOffMainThread: Bool = true
    }

    private let state = Mutex(State())

    var copyMatchingCount: Int { state.withLock { $0.copyMatchingCount } }
    var addCount: Int { state.withLock { $0.addCount } }
    var deleteCount: Int { state.withLock { $0.deleteCount } }
    var allCallsOffMainThread: Bool { state.withLock { $0.allCallsOffMainThread } }

    func setFailNextUpdate(_ value: Bool) {
        state.withLock { $0.failNextUpdate = value }
    }

    func copyMatching(service: String, account: String) -> (status: OSStatus, data: Data?) {
        let onMain = Thread.isMainThread
        return state.withLock { state in
            state.copyMatchingCount += 1
            if onMain { state.allCallsOffMainThread = false }
            guard let data = state.stored else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }

    func update(service: String, account: String, data: Data) -> OSStatus {
        let onMain = Thread.isMainThread
        return state.withLock { state in
            state.updateCount += 1
            if onMain { state.allCallsOffMainThread = false }
            guard state.stored != nil else { return errSecItemNotFound }
            if state.failNextUpdate { return errSecInteractionNotAllowed }
            state.stored = data
            return errSecSuccess
        }
    }

    func add(service: String, account: String, data: Data) -> OSStatus {
        let onMain = Thread.isMainThread
        return state.withLock { state in
            state.addCount += 1
            if onMain { state.allCallsOffMainThread = false }
            if state.stored != nil { return errSecDuplicateItem }
            state.stored = data
            return errSecSuccess
        }
    }

    func delete(service: String, account: String) -> OSStatus {
        let onMain = Thread.isMainThread
        return state.withLock { state in
            state.deleteCount += 1
            if onMain { state.allCallsOffMainThread = false }
            guard state.stored != nil else { return errSecItemNotFound }
            state.stored = nil
            return errSecSuccess
        }
    }
}
