import XCTest
import CoreFoundation
import Foundation
import Preferences
@testable import UIShared

@MainActor
final class PreferenceFixture {
    enum Rejection: Error {
        case collision
        case inconsistentMetadata
        case defaultsUnavailable
        case released
        case cleanupFailed(body: (any Error)?, cleanup: any Error)
    }

    let namespace: String
    private var active = true
    private var openedDefaults = false

    private init(namespace: String) {
        self.namespace = namespace
    }

    static func withFreshSuite(_ body: @MainActor (PreferenceFixture) async throws -> Void) async throws {
        try Task.checkCancellation()
        let namespace = "VoxPocket.UISharedTests.preference-fixture.\(UUID().uuidString)"
        try await requireVacant(namespace)
        try Task.checkCancellation()
        let fixture = PreferenceFixture(namespace: namespace)
        // 先绑定已签发记录的清理，再允许构造 defaults 或执行可能抛错的异步测试体。
        let cleanup = { try await fixture.cleanup() }
        let bodyFailure: (any Error)?
        do {
            try await body(fixture)
            bodyFailure = nil
        } catch {
            bodyFailure = error
        }
        do {
            _ = try await cleanup()
        } catch {
            throw Rejection.cleanupFailed(body: bodyFailure, cleanup: error)
        }
        if let bodyFailure { throw bodyFailure }
    }

    func defaults() throws -> sending UserDefaults {
        guard active else { throw Rejection.released }
        guard let defaults = UserDefaults(suiteName: namespace) else {
            throw Rejection.defaultsUnavailable
        }
        openedDefaults = true
        return defaults
    }

    // 碰撞控制只能检查本次已签发的记录，不能传入名称或签发第二份清理权限。
    func checkVacancy() async throws {
        try await Self.requireVacant(namespace)
    }

    func hasStoredKeys() async throws -> Bool {
        let counts = try await Self.keyCounts(namespace)
        return counts.contains { ($0 ?? 0) > 0 }
    }

    @discardableResult
    func cleanup() async throws -> Bool {
        // 返回值只表示本记录是否尝试清理，不声明落盘或同步成功；错误不重试。
        guard active else { return false }
        active = false
        guard openedDefaults else { return false }
        let namespace = namespace
        try await Task.detached {
            guard let defaults = UserDefaults(suiteName: namespace) else {
                throw Rejection.defaultsUnavailable
            }
            defaults.removePersistentDomain(forName: namespace)
        }.value
        return true
    }

    private nonisolated static func requireVacant(_ namespace: String) async throws {
        let first = try await keyCounts(namespace)
        guard !first.contains(where: { ($0 ?? 0) > 0 }) else { throw Rejection.collision }
        let second = try await keyCounts(namespace)
        guard !second.contains(where: { ($0 ?? 0) > 0 }) else { throw Rejection.collision }
        guard first == second else { throw Rejection.inconsistentMetadata }
    }

    private nonisolated static func keyCounts(_ namespace: String) async throws -> [Int?] {
        try await Task.detached {
            // 只取新名称的键数量，不读取值、枚举域、访问文件或强制同步。
            let anyHost = CFPreferencesCopyKeyList(namespace as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            var counts = [anyHost.map { CFArrayGetCount($0) }]
            #if os(macOS)
            let currentHost = CFPreferencesCopyKeyList(namespace as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
            counts.append(currentHost.map { CFArrayGetCount($0) })
            #endif
            guard counts.allSatisfy({ ($0 ?? 0) >= 0 }) else { throw Rejection.inconsistentMetadata }
            return counts
        }.value
    }

    // nil/零只是未发现碰撞；UUID 不是系统预留，并发占用及异常退出仍有局限。
}

@MainActor
final class LLMProviderSettingsViewModelTests: XCTestCase {
    func testStageSelectionsPersistIndependentlyAndDefaultToRealtime() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let model = LLMProviderSettingsViewModel(preferences: store)
            await model.load()
            XCTAssertEqual(model.speechModel, .realtime)
            XCTAssertEqual(model.localASR, .appleSpeech)
            XCTAssertEqual(model.convergenceStrategy, .cloudOnly)
            XCTAssertEqual(model.realtimeStreamModel, .maiTranscribe2)
            XCTAssertTrue(model.refinementEnabled)
            XCTAssertTrue(model.hasSpeechWarning)
            XCTAssertTrue(model.speechStatus.contains("回退"))
            await model.updateLocalASR(.whisperKit)
            await model.updateConvergenceStrategy(.localOnly)
            XCTAssertFalse(model.hasSpeechWarning)
            XCTAssertTrue(model.speechStatus.contains("不发起云端语音请求"))
            XCTAssertTrue(model.speechStatus.contains("独立控制"))
            XCTAssertTrue(model.hasTextWarning)
            await model.updateRefinementEnabled(false)
            XCTAssertFalse(model.hasTextWarning)
            await model.updateConvergenceStrategy(.llmMerge)
            await model.updateSpeechModel(.batch)
            await model.updateIntentModel(.azureFoundry)
            await model.updateToneModel(.appleIntelligence)
            await model.updateProvider(.appleIntelligence)
            await model.updateSkipContentAnalysis(false)
            XCTAssertTrue(model.skipContentAnalysis)
            let restored = LLMProviderSettingsViewModel(preferences: store)
            await restored.load()
            XCTAssertEqual(restored.localASR, .whisperKit)
            XCTAssertEqual(restored.convergenceStrategy, .llmMerge)
            XCTAssertFalse(restored.refinementEnabled)
            XCTAssertEqual(restored.speechModel, .batch)
            XCTAssertEqual(restored.intentModel, .azureFoundry)
            XCTAssertEqual(restored.toneModel, .appleIntelligence)
            XCTAssertEqual(restored.selectedProvider, .appleIntelligence)
            XCTAssertTrue(restored.skipContentAnalysis)
        }
    }

    func testWhisperKitWithConfiguredCloudClarifiesAppleSpeechRuntimeFallback() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let model = LLMProviderSettingsViewModel(preferences: store, availability: .init(
                batchConfigured: true,
                realtimeCredentialsConfigured: true,
                maiRealtimeDeployment: "fixture-mai"
            ))
            await model.load()
            await model.updateLocalASR(.whisperKit)
            XCTAssertTrue(model.speechStatus.contains("仅在「仅用本地」或云端未配置时生效"))
            XCTAssertTrue(model.speechStatus.contains("运行时失败兜底仍由 Apple Speech 承担"))
        }
    }

    func testDeploymentMustBeSavedAndValidBeforeShowingReady() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let model = LLMProviderSettingsViewModel(preferences: store, availability: .init(
                batchConfigured: true, realtimeCredentialsConfigured: true, textConfigured: true, textModelName: "fixture-text"
            ))
            await model.load()
            XCTAssertFalse(model.realtimeReady)
            model.realtimeDeploymentDraft = "fixture-live"
            XCTAssertFalse(model.realtimeReady)
            await model.load()
            XCTAssertEqual(model.realtimeDeploymentDraft, "fixture-live")
            await model.saveRealtimeDeployment()
            XCTAssertTrue(model.realtimeReady)
            model.realtimeDeploymentDraft = "https://invalid.example"
            await model.saveRealtimeDeployment()
            let stored: String? = await store.getValue(for: .realtimeDeployment)
            XCTAssertEqual(stored, "fixture-live")
            XCTAssertTrue(model.deploymentMessage?.contains("部署名") == true)
        }
    }

    func testRealtimeStreamModelSwitchPersistsDeploymentsAndReadiness() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let model = LLMProviderSettingsViewModel(preferences: store, availability: .init(
                batchConfigured: true, realtimeCredentialsConfigured: true,
                gptRealtimeDeployment: "fixture-gpt", maiRealtimeDeployment: "fixture-mai"
            ))
            await model.load()
            XCTAssertEqual(model.realtimeStreamModel, .maiTranscribe2)
            model.gptRealtimeDeploymentDraft = "fixture-gpt-custom"
            model.maiRealtimeDeploymentDraft = "fixture-mai-custom"
            await model.saveStreamDeployments()
            XCTAssertTrue(model.realtimeReady)
            XCTAssertTrue(model.speechStatus.contains("MAI-Transcribe-2"))
            await model.updateRealtimeStreamModel(.gptRealtime)
            XCTAssertTrue(model.realtimeReady)
            XCTAssertTrue(model.speechStatus.contains("GPT 流式"))
            let restored = LLMProviderSettingsViewModel(preferences: store, availability: model.availability)
            await restored.load()
            XCTAssertEqual(restored.realtimeStreamModel, .gptRealtime)
            XCTAssertEqual(restored.gptRealtimeDeploymentDraft, "fixture-gpt-custom")
            XCTAssertEqual(restored.maiRealtimeDeploymentDraft, "fixture-mai-custom")
        }
    }

    func testMAIOnlyAvailabilityUsesMAIUntilUserExplicitlySelectsGPT() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let availability = ModelSettingsAvailability(
                batchConfigured: true,
                realtimeCredentialsConfigured: true,
                gptRealtimeDeployment: "",
                maiRealtimeDeployment: "example-mai"
            )
            let model = LLMProviderSettingsViewModel(preferences: store, availability: availability)
            await model.load()
            XCTAssertEqual(model.realtimeStreamModel, .maiTranscribe2)
            XCTAssertTrue(model.realtimeReady)

            await model.updateRealtimeStreamModel(.gptRealtime)
            XCTAssertFalse(model.realtimeReady)

            let restored = LLMProviderSettingsViewModel(preferences: store, availability: availability)
            await restored.load()
            XCTAssertEqual(restored.realtimeStreamModel, .gptRealtime)
            XCTAssertFalse(restored.realtimeReady)
        }
    }

    func testInvalidStreamDeploymentDoesNotPersist() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let model = LLMProviderSettingsViewModel(preferences: store)
            await model.load()
            model.maiRealtimeDeploymentDraft = "https://invalid.example"
            await model.saveStreamDeployments()
            let stored: String? = await store.getValue(for: .maiRealtimeDeployment)
            XCTAssertNil(stored)
            XCTAssertTrue(model.deploymentMessage?.contains("部署名") == true)
        }
    }

    func testLoadDefaultProviderIsAzureFoundry() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let viewModel = LLMProviderSettingsViewModel(preferences: store)

            await viewModel.load()

            XCTAssertEqual(viewModel.selectedProvider, .azureFoundry)
        }
    }

    func testUpdateProviderPersistsSelection() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let viewModel = LLMProviderSettingsViewModel(preferences: store)

            await viewModel.updateProvider(.azureFoundry)

            let stored: String? = await store.getValue(for: .llmProvider)
            XCTAssertEqual(stored, LLMProviderSelection.azureFoundry.rawValue)
        }
    }

    func testSavedAppleSelectionIsNotOverwrittenByNewDefault() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            await store.setValue(LLMProviderSelection.appleIntelligence.rawValue, for: .llmProvider)
            let viewModel = LLMProviderSettingsViewModel(preferences: store)
            await viewModel.load()
            XCTAssertEqual(viewModel.selectedProvider, .appleIntelligence)
        }
    }

    func testLLMMergeWithAppleIntelligenceReflectsAvailabilityAndTransparentFallback() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)

            let unavailable = LLMProviderSettingsViewModel(
                preferences: store,
                availability: .init(
                    batchConfigured: true,
                    realtimeCredentialsConfigured: true,
                    maiRealtimeDeployment: "fixture-mai",
                    appleIntelligenceAvailable: false
                )
            )
            await unavailable.load()
            await unavailable.updateProvider(.appleIntelligence)
            await unavailable.updateConvergenceStrategy(.llmMerge)
            XCTAssertFalse(unavailable.isLLMMergeReady)
            XCTAssertTrue(unavailable.hasSpeechWarning)
            XCTAssertTrue(unavailable.hasTextWarning)
            XCTAssertTrue(unavailable.speechStatus.contains("Apple Intelligence 当前不可用"))
            XCTAssertTrue(unavailable.speechStatus.contains("回退仅用云端"))
            XCTAssertFalse(unavailable.speechStatus.contains("启用 LLM 双路合并"))
            XCTAssertTrue(unavailable.textWarningMessage.contains("Apple Intelligence 当前不可用"))

            // 即使关闭文本润色，只要选择 llmMerge 且 Apple Intelligence 不可用，仍应准确告警
            await unavailable.updateRefinementEnabled(false)
            XCTAssertTrue(unavailable.hasSpeechWarning)
            XCTAssertTrue(unavailable.hasTextWarning)

            // 切回仅用云端且关闭润色后，无告警
            await unavailable.updateConvergenceStrategy(.cloudOnly)
            XCTAssertFalse(unavailable.hasSpeechWarning)
            XCTAssertFalse(unavailable.hasTextWarning)

            let available = LLMProviderSettingsViewModel(
                preferences: store,
                availability: .init(
                    batchConfigured: true,
                    realtimeCredentialsConfigured: true,
                    maiRealtimeDeployment: "fixture-mai",
                    appleIntelligenceAvailable: true
                )
            )
            await available.load()
            await available.updateProvider(.appleIntelligence)
            await available.updateConvergenceStrategy(.llmMerge)
            XCTAssertTrue(available.isLLMMergeReady)
            XCTAssertFalse(available.hasSpeechWarning)
            XCTAssertFalse(available.hasTextWarning)
            XCTAssertTrue(available.speechStatus.contains("启用 LLM 双路合并（Apple Intelligence）"))
        }
    }

    func testLLMMergeWithUnconfiguredAzureWarnsOnSpeechAndText() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let model = LLMProviderSettingsViewModel(
                preferences: store,
                availability: .init(
                    batchConfigured: true,
                    realtimeCredentialsConfigured: true,
                    textConfigured: false,
                    maiRealtimeDeployment: "fixture-mai",
                    appleIntelligenceAvailable: true
                )
            )
            await model.load()
            await model.updateProvider(.azureFoundry)
            await model.updateConvergenceStrategy(.llmMerge)
            XCTAssertFalse(model.isLLMMergeReady)
            XCTAssertTrue(model.hasSpeechWarning)
            XCTAssertTrue(model.hasTextWarning)
            XCTAssertTrue(model.speechStatus.contains("文本模型未配置"))
            XCTAssertTrue(model.speechStatus.contains("回退仅用云端"))
        }
    }

    func testVolcengineSeedASRSelectionSaveClearAndAvailabilityRefreshWithoutAzure() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let credStore = InMemoryVolcengineCredentialStore()
            let actions = VolcengineCredentialsActions.backed(by: credStore) { stored in
                ModelSettingsAvailability(
                    batchConfigured: false,
                    realtimeCredentialsConfigured: false,
                    textConfigured: false,
                    appleIntelligenceAvailable: true,
                    volcengineConfigured: stored?.isComplete == true,
                    volcengineCredentialSource: stored?.isComplete == true ? .keychain : .none,
                    volcengineMaskedAppID: stored?.maskedAppID ?? "",
                    volcengineResourceID: stored?.resourceID ?? "",
                    volcengineEndpoint: stored?.endpoint ?? ""
                )
            }
            let initialAvailability = await actions.refreshAvailability()
            let model = LLMProviderSettingsViewModel(
                preferences: store,
                availability: initialAvailability,
                volcengineActions: actions
            )
            await model.load()
            await model.updateRealtimeStreamModel(.volcengineSeedASR)
            XCTAssertEqual(model.realtimeStreamModel, .volcengineSeedASR)
            XCTAssertFalse(model.realtimeReady)
            XCTAssertTrue(model.hasSpeechWarning)
            XCTAssertTrue(model.speechStatus.contains("豆包 Seed-ASR 未配置凭据"))

            // 非法空凭据拒绝保存，状态保持未配置
            model.volcengineAppIDDraft = "   "
            model.volcengineAccessTokenDraft = ""
            await model.saveVolcengineCredentials()
            XCTAssertTrue(model.volcengineStatusIsError)
            XCTAssertFalse(model.realtimeReady)

            // 保存有效凭据后立即就绪（无需 Azure Batch），且清空草稿避免明文滞留
            model.volcengineAppIDDraft = "1234567890"
            model.volcengineAccessTokenDraft = "fixture-secret-token-xyz"
            model.volcengineResourceIDDraft = "volc.bigasr.sauc.duration"
            await model.saveVolcengineCredentials()
            XCTAssertFalse(model.volcengineStatusIsError)
            XCTAssertTrue(model.volcengineAppIDDraft.isEmpty)
            XCTAssertTrue(model.volcengineAccessTokenDraft.isEmpty)
            XCTAssertTrue(model.availability.volcengineConfigured)
            XCTAssertEqual(model.availability.volcengineCredentialSource, .keychain)
            XCTAssertEqual(model.availability.volcengineMaskedAppID, "12••••90")
            XCTAssertTrue(model.realtimeReady)
            XCTAssertFalse(model.hasSpeechWarning)
            XCTAssertTrue(model.speechStatus.contains("豆包 Seed-ASR"))
            XCTAssertFalse(model.volcengineConfigurationStatusText.contains("fixture-secret-token-xyz"))

            // 清除凭据后立即刷新回未配置并触发告警
            await model.clearVolcengineCredentials()
            XCTAssertFalse(model.availability.volcengineConfigured)
            XCTAssertFalse(model.realtimeReady)
            XCTAssertTrue(model.hasSpeechWarning)
            XCTAssertNil(credStore.load())
        }
    }

    func testOpenAICompatibleProviderSaveWithoutKeyWithKeyValidationAndClear() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            let store = UserDefaultsPreferencesStore(defaults: defaults)
            let credStore = InMemoryOpenAICompatibleLLMCredentialStore()
            let actions = OpenAICompatibleCredentialsActions.backed(by: credStore) { stored in
                ModelSettingsAvailability(
                    batchConfigured: true,
                    realtimeCredentialsConfigured: true,
                    textConfigured: false,
                    appleIntelligenceAvailable: false,
                    openAICompatibleConfigured: stored?.isComplete == true,
                    openAICompatibleIsLoopback: stored?.isLoopbackEndpoint == true,
                    openAICompatibleCredentialSource: stored?.isComplete == true ? .keychain : .none,
                    openAICompatibleBaseURL: stored?.baseURL ?? "",
                    openAICompatibleModel: stored?.model ?? "",
                    openAICompatibleHasAPIKey: stored?.hasAPIKey ?? false
                )
            }
            let initialAvailability = await actions.refreshAvailability()
            let model = LLMProviderSettingsViewModel(
                preferences: store,
                availability: initialAvailability,
                openAICompatibleActions: actions
            )
            await model.load()
            await model.updateProvider(.openAICompatible)
            XCTAssertEqual(model.selectedProvider, .openAICompatible)
            XCTAssertTrue(model.hasTextWarning)
            XCTAssertTrue(model.textWarningMessage.contains("Base URL"))

            // 公网明文 HTTP 实时校验失败且拒绝保存
            model.openAICompatibleBaseURLDraft = "http://public.example.invalid/v1"
            model.openAICompatibleModelDraft = "qwen3:4b"
            XCTAssertNotNil(model.openAICompatibleBaseURLValidationError)
            await model.saveOpenAICompatibleCredentials()
            XCTAssertTrue(model.openAICompatibleStatusIsError)
            XCTAssertFalse(model.availability.openAICompatibleConfigured)
            XCTAssertTrue(model.hasTextWarning)

            // 本机 loopback HTTP + 无 API Key 即可保存并就绪
            model.openAICompatibleBaseURLDraft = "http://127.0.0.1:11434/v1"
            model.openAICompatibleModelDraft = "qwen3:4b"
            model.openAICompatibleAPIKeyDraft = ""
            XCTAssertNil(model.openAICompatibleBaseURLValidationError)
            await model.saveOpenAICompatibleCredentials()
            XCTAssertFalse(model.openAICompatibleStatusIsError)
            XCTAssertTrue(model.availability.openAICompatibleConfigured)
            XCTAssertTrue(model.availability.openAICompatibleIsLoopback)
            XCTAssertFalse(model.availability.openAICompatibleHasAPIKey)
            XCTAssertFalse(model.hasTextWarning)
            XCTAssertTrue(model.openAICompatibleConfigurationStatusText.contains("本机 loopback"))
            XCTAssertTrue(model.openAICompatibleConfigurationStatusText.contains("无 API Key"))

            // 带 API Key 的 HTTPS 配置保存后立即清空草稿，不泄露明文
            model.openAICompatibleBaseURLDraft = "https://gateway.example.invalid/v1"
            model.openAICompatibleModelDraft = "qwen2.5:7b"
            model.openAICompatibleAPIKeyDraft = "sk-fixture-secret-key-42"
            await model.saveOpenAICompatibleCredentials()
            XCTAssertFalse(model.openAICompatibleStatusIsError)
            XCTAssertTrue(model.openAICompatibleAPIKeyDraft.isEmpty)
            XCTAssertTrue(model.availability.openAICompatibleConfigured)
            XCTAssertFalse(model.availability.openAICompatibleIsLoopback)
            XCTAssertTrue(model.availability.openAICompatibleHasAPIKey)
            XCTAssertTrue(model.openAICompatibleConfigurationStatusText.contains("HTTPS"))
            XCTAssertFalse(model.openAICompatibleConfigurationStatusText.contains("sk-fixture-secret-key-42"))

            // 清除后立即回退未配置并触发文本告警
            await model.clearOpenAICompatibleCredentials()
            XCTAssertFalse(model.availability.openAICompatibleConfigured)
            XCTAssertTrue(model.hasTextWarning)
            XCTAssertNil(credStore.load())
        }
    }
}

@MainActor
final class PreferenceFixtureTests: XCTestCase {
    private enum SetupFailure: Error { case intentional }

    func testFreshAllocationsAreDistinctAndCleanupIsScoped() async throws {
        try await PreferenceFixture.withFreshSuite { first in
            let firstDefaults = try first.defaults()
            try await PreferenceFixture.withFreshSuite { second in
                XCTAssertNotEqual(first.namespace, second.namespace)
                let firstHasKeys = try await first.hasStoredKeys()
                let secondHasKeys = try await second.hasStoredKeys()
                XCTAssertFalse(firstHasKeys)
                XCTAssertFalse(secondHasKeys)
                firstDefaults.set("fixture-survivor", forKey: "fixture-control")
                let secondDefaults = try second.defaults()
                secondDefaults.set("fixture-inner", forKey: "fixture-control")
            }
            XCTAssertEqual(firstDefaults.string(forKey: "fixture-control"), "fixture-survivor")
        }
    }

    func testCollisionCheckRefusesOwnedStateWithoutDeletingIt() async throws {
        try await PreferenceFixture.withFreshSuite { fixture in
            let defaults = try fixture.defaults()
            defaults.set("fixture-value", forKey: "fixture-control")
            do {
                try await fixture.checkVacancy()
                XCTFail("已签发测试域中的碰撞必须被拒绝")
            } catch PreferenceFixture.Rejection.collision {
                // 仅控制已签发的新域；拒绝不得删除其中的合成数据。
            }
            XCTAssertEqual(defaults.string(forKey: "fixture-control"), "fixture-value")
        }
    }

    func testNormalCompletionAwaitsWorkAndCleanupIsIdempotent() async throws {
        var issued: PreferenceFixture?
        try await PreferenceFixture.withFreshSuite { fixture in
            issued = fixture
            let defaults = try fixture.defaults()
            defaults.set("fixture-value", forKey: "fixture-control")
            await Task.yield()
            XCTAssertEqual(defaults.string(forKey: "fixture-control"), "fixture-value")
        }
        let fixture = try XCTUnwrap(issued)
        let hasKeys = try await fixture.hasStoredKeys()
        XCTAssertFalse(hasKeys)
        let cleanedAgain = try await fixture.cleanup()
        let cleanedTwice = try await fixture.cleanup()
        XCTAssertFalse(cleanedAgain)
        XCTAssertFalse(cleanedTwice)
        do {
            _ = try fixture.defaults()
            XCTFail("已结束的记录不得重新打开 defaults")
        } catch PreferenceFixture.Rejection.released {
            // 重复清理不能恢复使用权。
        }
    }

    func testThrowingPartialSetupCleansIssuedSuite() async throws {
        var issued: PreferenceFixture?
        do {
            try await PreferenceFixture.withFreshSuite { fixture in
                issued = fixture
                let defaults = try fixture.defaults()
                defaults.set("fixture-partial", forKey: "fixture-control")
                throw SetupFailure.intentional
            }
            XCTFail("部分初始化的错误必须保留")
        } catch SetupFailure.intentional {
            // 构造存储或 ViewModel 之前抛错，仍须结束这份分配的清理。
        }
        let fixture = try XCTUnwrap(issued)
        let hasKeys = try await fixture.hasStoredKeys()
        XCTAssertFalse(hasKeys)
    }
}
