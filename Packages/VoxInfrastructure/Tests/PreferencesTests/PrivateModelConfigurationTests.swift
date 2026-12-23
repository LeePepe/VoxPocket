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

    func testOverlappingSaveClearAndRefreshAreStrictlySerializedWithoutStaleRestore() async throws {
        let backend = FakeKeychainItemBackend()
        let store = KeychainVolcengineCredentialStore(
            service: "com.leepepe.voxpocket.fake-serial",
            backend: backend
        )

        // 在首次 save 进入 backend.add 时阻塞，随后并发提交 clear 与 load，验证三者严格按 FIFO 串行执行：
        // save 完整结束后 clear 才开始，clear 完成后 load 读到 nil，且绝不会被旧 save 回写恢复。
        let allowAddFinish = DispatchSemaphore(value: 0)
        var saveTask: Task<Void, any Error>?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            backend.configureAddGate(
                onEnter: { continuation.resume() },
                release: allowAddFinish
            )
            let first = VolcengineCredentials(appID: "1234500001", accessToken: "token-serial-1")
            saveTask = Task {
                try await store.saveAsync(first)
            }
        }

        var clearTask: Task<Void, any Error>?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            clearTask = Task {
                continuation.resume()
                try await store.clearAsync()
            }
        }
        // 等待 clearTask 把 delete 入队到串行队列后再提交 refreshTask，避免并发 Task 启动竞态导致
        // refreshTask 先于 clearTask 入队；save 仍被 allowAddFinish 阻塞，三者顺序确定为 save -> clear -> load。
        try await Task.sleep(for: .milliseconds(50))
        let refreshTask = Task {
            await store.loadAsync()
        }

        // 在 save 尚未释放前，clear 与 load 均不得抢跑执行
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(backend.deleteCount, 0)
        XCTAssertEqual(backend.copyMatchingCount, 0)

        allowAddFinish.signal()
        try await saveTask?.value
        try await clearTask?.value
        let refreshed = await refreshTask.value

        XCTAssertNil(refreshed)
        XCTAssertNil(store.load())
        XCTAssertEqual(backend.operationLog, ["update", "add", "delete", "copyMatching"])
        XCTAssertTrue(backend.allCallsOffMainThread)

        // 反向验证：先阻塞 load（读旧值），并发发起 save（新值），确保旧 load 不会把新 save 的缓存覆盖回旧值。
        let second = VolcengineCredentials(appID: "1234500002", accessToken: "token-serial-2")
        try await store.saveAsync(second)
        let allowReadFinish = DispatchSemaphore(value: 0)
        var staleReadTask: Task<VolcengineCredentials?, Never>?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            backend.configureReadGate(
                onEnter: { continuation.resume() },
                release: allowReadFinish
            )
            staleReadTask = Task {
                await store.loadAsync()
            }
        }

        let third = VolcengineCredentials(appID: "1234500003", accessToken: "token-serial-3")
        let newerSaveTask = Task {
            try await store.saveAsync(third)
        }
        try await Task.sleep(for: .milliseconds(30))
        allowReadFinish.signal()

        let readResult = await staleReadTask?.value
        try await newerSaveTask.value
        XCTAssertEqual(readResult, second)
        XCTAssertEqual(store.load(), third)
        let finalLoaded = await store.loadAsync()
        XCTAssertEqual(finalLoaded, third)
    }

    func testOpenAICompatiblePrivateConfigValidationLoopbackHTTPSAndOptionalAPIKey() async throws {
        // 本机 loopback HTTP + 无 apiKey 放行
        let loopbackData = try JSONSerialization.data(withJSONObject: [
            "openAICompatible": [
                "baseURL": "http://127.0.0.1:11434/v1",
                "model": "qwen3:4b"
            ]
        ])
        let loopbackURL = try makeFile(data: loopbackData)
        defer { try? FileManager.default.removeItem(at: loopbackURL.deletingLastPathComponent()) }

        let loopbackResult = try await DefaultPrivateModelConfigurationLoader(fileURL: loopbackURL).load(environment: [:])
        XCTAssertTrue(loopbackResult.loadedPrivateFile)
        XCTAssertEqual(loopbackResult.environmentValues["VOX_OPENAI_COMPATIBLE_BASE_URL"], "http://127.0.0.1:11434/v1")
        XCTAssertEqual(loopbackResult.environmentValues["VOX_OPENAI_COMPATIBLE_MODEL"], "qwen3:4b")
        XCTAssertNil(loopbackResult.environmentValues["VOX_OPENAI_COMPATIBLE_API_KEY"])

        // 环境变量优先级覆盖私密文件
        let overridden = try await DefaultPrivateModelConfigurationLoader(fileURL: loopbackURL).load(environment: [
            "VOX_OPENAI_COMPATIBLE_BASE_URL": "https://gateway.example.invalid/v1",
            "VOX_OPENAI_COMPATIBLE_MODEL": "qwen2.5:7b",
            "VOX_OPENAI_COMPATIBLE_API_KEY": "env-secret-key"
        ])
        XCTAssertEqual(overridden.environmentValues["VOX_OPENAI_COMPATIBLE_BASE_URL"], "https://gateway.example.invalid/v1")
        XCTAssertEqual(overridden.environmentValues["VOX_OPENAI_COMPATIBLE_MODEL"], "qwen2.5:7b")
        XCTAssertEqual(overridden.environmentValues["VOX_OPENAI_COMPATIBLE_API_KEY"], "env-secret-key")
        XCTAssertEqual(overridden.privateFileEnvironmentValues["VOX_OPENAI_COMPATIBLE_BASE_URL"], "http://127.0.0.1:11434/v1")

        // 远端 HTTPS + apiKey 放行
        let httpsData = try JSONSerialization.data(withJSONObject: [
            "openAICompatible": [
                "baseURL": "https://api.example.invalid/v1",
                "model": "example-model",
                "apiKey": "secret-gateway-key-9876"
            ]
        ])
        let httpsConfig = try PrivateModelConfiguration.decode(httpsData)
        let httpsDefaults = try httpsConfig.environmentDefaults()
        XCTAssertEqual(httpsDefaults["VOX_OPENAI_COMPATIBLE_BASE_URL"], "https://api.example.invalid/v1")
        XCTAssertEqual(httpsDefaults["VOX_OPENAI_COMPATIBLE_API_KEY"], "secret-gateway-key-9876")

        // localhost 与 IPv6 ::1 均被识别为 loopback
        XCTAssertTrue(OpenAICompatibleLLMCredentials(baseURL: "http://localhost:1234/v1", model: "qwen3:4b").isLoopbackEndpoint)
        XCTAssertTrue(OpenAICompatibleLLMCredentials(baseURL: "http://[::1]:11434/v1", model: "qwen3:4b").isLoopbackEndpoint)
        XCTAssertFalse(OpenAICompatibleLLMCredentials(baseURL: "https://api.example.invalid/v1", model: "qwen3:4b").isLoopbackEndpoint)

        // 公网明文 HTTP、带 userinfo、带 query/fragment、空 model、非法 API Key 必须全部拒绝
        let invalidPayloads: [[String: Any]] = [
            ["openAICompatible": ["baseURL": "http://api.example.invalid/v1", "model": "qwen3:4b"]],
            ["openAICompatible": ["baseURL": "http://192.168.1.10:11434/v1", "model": "qwen3:4b"]],
            ["openAICompatible": ["baseURL": "https://user:pass@api.example.invalid/v1", "model": "qwen3:4b"]],
            ["openAICompatible": ["baseURL": "http://127.0.0.1:11434/v1?secret=1", "model": "qwen3:4b"]],
            ["openAICompatible": ["baseURL": "http://127.0.0.1:11434/v1#frag", "model": "qwen3:4b"]],
            ["openAICompatible": ["baseURL": "http://127.0.0.1:11434/v1", "model": "   "]],
            ["openAICompatible": ["baseURL": "http://127.0.0.1:11434/v1", "model": "qwen3:4b", "apiKey": "bad\nkey"]]
        ]
        for payload in invalidPayloads {
            let data = try JSONSerialization.data(withJSONObject: payload)
            let config = try PrivateModelConfiguration.decode(data)
            XCTAssertThrowsError(try config.environmentDefaults()) { error in
                XCTAssertEqual(error as? PrivateModelConfigurationError, .invalidFields)
            }
        }
    }

    func testOpenAICompatibleKeychainStoreSerialAsyncUpdateClearAndRedaction() async throws {
        let backend = FakeKeychainItemBackend()
        let store = KeychainOpenAICompatibleLLMCredentialStore(
            service: "com.leepepe.voxpocket.openai-compat.fake",
            backend: backend
        )

        // 无 API Key 的本机 Ollama 配置也可保存并标记为就绪
        let noKey = OpenAICompatibleLLMCredentials(
            baseURL: "http://127.0.0.1:11434/v1",
            model: "qwen3:4b",
            apiKey: ""
        )
        XCTAssertTrue(noKey.isComplete)
        XCTAssertTrue(noKey.isLoopbackEndpoint)
        XCTAssertFalse(noKey.hasAPIKey)
        try await store.saveAsync(noKey)
        XCTAssertEqual(backend.deleteCount, 0)
        XCTAssertEqual(backend.addCount, 1)
        XCTAssertTrue(backend.allCallsOffMainThread)
        let loadedNoKey = await store.loadAsync()
        XCTAssertEqual(loadedNoKey, noKey)

        // 原地更新为带 API Key 的远端 HTTPS 配置；description / debugDescription / Mirror 严禁泄露密钥
        let withKey = OpenAICompatibleLLMCredentials(
            baseURL: "https://gateway.example.invalid/v1",
            model: "qwen2.5:7b",
            apiKey: "sk-super-secret-openai-compat-9999"
        )
        XCTAssertTrue(withKey.isComplete)
        XCTAssertFalse(withKey.isLoopbackEndpoint)
        XCTAssertTrue(withKey.hasAPIKey)
        XCTAssertFalse(String(describing: withKey).contains("sk-super-secret-openai-compat-9999"))
        XCTAssertFalse(String(reflecting: withKey).contains("sk-super-secret-openai-compat-9999"))

        // 更新失败时不删除旧条目，原有配置完整保留
        backend.setFailNextUpdate(true)
        do {
            try await store.saveAsync(withKey)
            XCTFail("Expected storageFailure when update fails")
        } catch let error as OpenAICompatibleLLMCredentialStoreError {
            XCTAssertEqual(error, .storageFailure)
        }
        XCTAssertEqual(backend.deleteCount, 0)
        XCTAssertEqual(store.load(), noKey)

        // 恢复后原地 update 成功
        backend.setFailNextUpdate(false)
        try await store.saveAsync(withKey)
        XCTAssertEqual(backend.deleteCount, 0)
        XCTAssertEqual(backend.addCount, 1)
        let loadedWithKey = await store.loadAsync()
        XCTAssertEqual(loadedWithKey, withKey)
        XCTAssertTrue(backend.allCallsOffMainThread)

        // 显式 clear 才调用 delete
        try await store.clearAsync()
        XCTAssertEqual(backend.deleteCount, 1)
        let afterClear = await store.loadAsync()
        XCTAssertNil(afterClear)

        // 非法公网 HTTP / 空 model 在 saveAsync 前即被拒绝
        do {
            try await store.saveAsync(OpenAICompatibleLLMCredentials(baseURL: "http://example.invalid/v1", model: "m"))
            XCTFail("Expected invalidBaseURL")
        } catch let error as OpenAICompatibleLLMCredentialStoreError {
            XCTAssertEqual(error, .invalidBaseURL)
        }
        do {
            try await store.saveAsync(OpenAICompatibleLLMCredentials(baseURL: "http://127.0.0.1:11434/v1", model: " "))
            XCTFail("Expected invalidModel")
        } catch let error as OpenAICompatibleLLMCredentialStoreError {
            XCTAssertEqual(error, .invalidModel)
        }
    }

    @MainActor
    func testOpenAICompatibleKeychainLoadOnMainThreadNeverBlocks() {
        let backend = FakeKeychainItemBackend()
        let store = KeychainOpenAICompatibleLLMCredentialStore(
            service: "com.leepepe.voxpocket.openai-compat.main-thread",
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
    // Sendable: DispatchSemaphore is thread-safe for signaling/waiting across the test and background serial queue.
    private struct Gate: @unchecked Sendable {
        let onEnter: @Sendable () -> Void
        let release: DispatchSemaphore
    }

    private struct State: Sendable {
        var stored: Data?
        var failNextUpdate: Bool = false
        var copyMatchingCount: Int = 0
        var addCount: Int = 0
        var updateCount: Int = 0
        var deleteCount: Int = 0
        var allCallsOffMainThread: Bool = true
        var operationLog: [String] = []
        var addGate: Gate?
        var readGate: Gate?
    }

    private let state = Mutex(State())

    var copyMatchingCount: Int { state.withLock { $0.copyMatchingCount } }
    var addCount: Int { state.withLock { $0.addCount } }
    var deleteCount: Int { state.withLock { $0.deleteCount } }
    var allCallsOffMainThread: Bool { state.withLock { $0.allCallsOffMainThread } }
    var operationLog: [String] { state.withLock { $0.operationLog } }

    func setFailNextUpdate(_ value: Bool) {
        state.withLock { $0.failNextUpdate = value }
    }

    func configureAddGate(onEnter: @escaping @Sendable () -> Void, release: DispatchSemaphore) {
        state.withLock { $0.addGate = Gate(onEnter: onEnter, release: release) }
    }

    func configureReadGate(onEnter: @escaping @Sendable () -> Void, release: DispatchSemaphore) {
        state.withLock { $0.readGate = Gate(onEnter: onEnter, release: release) }
    }

    func copyMatching(service: String, account: String) -> (status: OSStatus, data: Data?) {
        let onMain = Thread.isMainThread
        let gate = state.withLock { state -> Gate? in
            state.copyMatchingCount += 1
            state.operationLog.append("copyMatching")
            if onMain { state.allCallsOffMainThread = false }
            let next = state.readGate
            state.readGate = nil
            return next
        }
        if let gate {
            gate.onEnter()
            gate.release.wait()
        }
        return state.withLock { state in
            guard let data = state.stored else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
    }

    func update(service: String, account: String, data: Data) -> OSStatus {
        let onMain = Thread.isMainThread
        return state.withLock { state in
            state.updateCount += 1
            state.operationLog.append("update")
            if onMain { state.allCallsOffMainThread = false }
            guard state.stored != nil else { return errSecItemNotFound }
            if state.failNextUpdate { return errSecInteractionNotAllowed }
            state.stored = data
            return errSecSuccess
        }
    }

    func add(service: String, account: String, data: Data) -> OSStatus {
        let onMain = Thread.isMainThread
        let gate = state.withLock { state -> Gate? in
            state.addCount += 1
            state.operationLog.append("add")
            if onMain { state.allCallsOffMainThread = false }
            let next = state.addGate
            state.addGate = nil
            return next
        }
        if let gate {
            gate.onEnter()
            gate.release.wait()
        }
        return state.withLock { state in
            if state.stored != nil { return errSecDuplicateItem }
            state.stored = data
            return errSecSuccess
        }
    }

    func delete(service: String, account: String) -> OSStatus {
        let onMain = Thread.isMainThread
        return state.withLock { state in
            state.deleteCount += 1
            state.operationLog.append("delete")
            if onMain { state.allCallsOffMainThread = false }
            guard state.stored != nil else { return errSecItemNotFound }
            state.stored = nil
            return errSecSuccess
        }
    }
}
