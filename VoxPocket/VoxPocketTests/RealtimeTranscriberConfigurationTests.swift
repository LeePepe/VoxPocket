import VoxCore
import Foundation
import Testing
import Persistence
import Preferences
import VoxLLM
import VoxSpeech
import VoxSpeechWhisperKit
import VoxKitBridge
import VoxWorkflow
@testable import VoxPocket

struct RealtimeTranscriberConfigurationTests {
    private func deployment(_ config: AzureRealtimeTranscriptionConfig) -> String? {
        Mirror(reflecting: config).children.first(where: { $0.label == "deployment" })?.value as? String
    }

    private var environment: [String: String] {
        ["AZURE_OPENAI_ENDPOINT": "https://example.invalid", "AZURE_API_KEY": "fixture-key"]
    }

    @MainActor @Test func textAvailabilityUsesStrictEndpointValidation() {
        var values = environment
        values["AZURE_FOUNDRY_ENDPOINT"] = "https://example.invalid"
        #expect(StageModelRouting.availability(environment: values).textConfigured)
        values["AZURE_FOUNDRY_ENDPOINT"] = "https://example.invalid#fragment"
        #expect(!StageModelRouting.availability(environment: values).textConfigured)
    }

    @MainActor @Test func realtimeIsOptInAndMacOSOnly() {
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: environment) == nil)
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: environment, deploymentOverride: "fixture-live-override") != nil)
        var values = environment
        values["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-live"
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values) != nil)
    }

    @MainActor @Test func selectedRealtimeStreamModelRoutesToItsDeployment() {
        var values = environment
        values["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-gpt"
        values["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-mai"
        let gpt = StageModelSettings(realtimeStreamModel: .gptRealtime)
        let mai = StageModelSettings(realtimeStreamModel: .maiTranscribe2)
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values, settings: gpt).map(deployment) == "fixture-gpt")
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values, settings: mai).map(deployment) == "fixture-mai")
        values.removeValue(forKey: "AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT")
        values.removeValue(forKey: "AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT")
        values["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-legacy"
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values, settings: mai).map(deployment) == "fixture-legacy")
        #expect(StageModelRouting.availability(environment: [
            "AZURE_OPENAI_ENDPOINT": "https://example.invalid",
            "AZURE_API_KEY": "fixture-key",
            "AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT": "fixture-gpt",
            "AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT": "fixture-mai"
        ]).gptRealtimeDeployment == "fixture-gpt")
    }

    @MainActor @Test func maiOnlyEnvironmentWithoutSavedPreferencesEnablesRealtimeSessionAndMatchesSettings() async throws {
        let suiteName = "RealtimeTranscriberConfigurationTests.MAIOnly.\(UUID())"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let store = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: suiteName)!)
        var values = environment
        values["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "example-mai"
        let availability = StageModelRouting.availability(environment: values)
        #expect(availability.gptRealtimeDeployment.isEmpty)
        #expect(availability.maiRealtimeDeployment == "example-mai")

        let stages = await StageModelSettings.load(from: store)
        #expect(!stages.hasExplicitRealtimeStreamModel)
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values, settings: stages).map(deployment) == "example-mai")
        #expect(StageModelRouting.resolvedSpeechModel(settings: stages, environment: values) == .realtime)

        await store.setValue(RealtimeStreamModelKind.gptRealtime.rawValue, for: .realtimeStreamModel)
        let reloaded = await StageModelSettings.load(from: store)
        #expect(reloaded.hasExplicitRealtimeStreamModel)
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values, settings: reloaded) == nil)
        #expect(StageModelRouting.resolvedSpeechModel(settings: reloaded, environment: values) == .batch)
    }

    @MainActor @Test func invalidRealtimeConfigurationKeepsBatchAvailable() {
        var values = environment
        values["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "../invalid"
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values) == nil)
        #expect(LLMAppConfig.transcriptionConfig(environment: values) != nil)
        values["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-live"
        values["AZURE_OPENAI_ENDPOINT"] = "https://example.invalid/path"
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values) == nil)
    }

    @MainActor @Test func legacySpeechKeyStillWorksAndRefinementIsUnchanged() {
        var values = environment
        values.removeValue(forKey: "AZURE_API_KEY")
        values["whisperkey"] = "fixture-speech-key"
        values["kimikey"] = "fixture-text-key"
        let before = LLMAppConfig.refinementAPIKey(environment: values)
        values["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-live"
        #if os(macOS)
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values) != nil)
        #endif
        #expect(LLMAppConfig.refinementAPIKey(environment: values) == before)
    }

    @MainActor @Test func stageSelectionsDriveTheActualSpeechRoute() {
        var values = environment
        values["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-live"
        let availability = StageModelRouting.availability(environment: values)
        #expect(StagePresetMapping.preset(settings: .init(), batchConfigured: availability.batchConfigured,
            realtimeConfigured: availability.realtimeCredentialsConfigured, azureTextConfigured: availability.textConfigured)
            .exportedPipeline().realtime == availability.realtimeCredentialsConfigured)
        #expect(StagePresetMapping.preset(settings: .init(speech: .batch), batchConfigured: true,
            realtimeConfigured: true, azureTextConfigured: true).exportedPipeline().realtime == false)
        #expect(StagePresetMapping.preset(settings: .init(speech: .appleSpeech), batchConfigured: true,
            realtimeConfigured: true, azureTextConfigured: true).exportedPipeline().speech == ["capture.microphone", "speech.apple"])
        #expect(StageModelRouting.availability(environment: [:]).batchConfigured == false)
    }

    @MainActor @Test func settingsDeploymentEnablesLegacyConfigurationWithoutChangingKeys() {
        let settings = StageModelSettings(realtimeDeployment: "fixture-live-override")
        let availability = StageModelRouting.availability(environment: environment)
        #expect(availability.batchConfigured)
        #expect(availability.realtimeCredentialsConfigured)
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: environment, deploymentOverride: settings.realtimeDeployment) != nil)
        #expect(availability.realtimeDeployment.isEmpty)
        #expect(availability.textModelName == "默认文本模型")
    }

    @MainActor @Test func analysisRoutingSkipsPreRefinementAnalysis() {
        let settings = StageModelSettings(intent: .azureFoundry, tone: .appleIntelligence, refinement: .azureFoundry, skipAnalysis: false)
        let preset = StagePresetMapping.preset(settings: settings, batchConfigured: true,
            realtimeConfigured: true, azureTextConfigured: true)
        let pipeline = preset.exportedPipeline()
        #expect(pipeline.analysis["intent"] == "skipped")
        #expect(pipeline.analysis["entities"] == "skipped")
        #expect(pipeline.analysis["tone"] == "skipped")
        #expect(pipeline.refine == "azureFoundry")
    }

    @MainActor @Test func defaultStreamModelPrefersMAIOverGPTWhenBothConfigured() {
        var values = environment
        values["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-gpt"
        values["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-mai"
        let defaults = StageModelSettings()
        #expect(defaults.realtimeStreamModel == .maiTranscribe2)
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values, settings: defaults).map(deployment) == "fixture-mai")
        #expect(LLMAppConfig.realtimeTranscriptionConfig(environment: values).map(deployment) == "fixture-mai")
    }

    @MainActor @Test func localOnlyAndConvergenceDriveLocalSourceAndMergerInjection() {
        var values = environment
        values["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-mai"

        let localApple = StageModelSettings(speech: .realtime, localASR: .appleSpeech, convergence: .localOnly)
        #expect(StageModelRouting.resolvedSpeechModel(settings: localApple, environment: values) == .appleSpeech)
        #expect(StageModelRouting.prepareSession(settings: localApple, environment: values, beforeSession: nil) is AppleSpeechTranscriber)

        let localWhisper = StageModelSettings(speech: .realtime, localASR: .whisperKit, convergence: .localOnly)
        #expect(StageModelRouting.resolvedSpeechModel(settings: localWhisper, environment: values) == .appleSpeech)
        #expect(StageModelRouting.prepareSession(settings: localWhisper, environment: values, beforeSession: nil) is HybridLocalWhisperTranscriber)

        let dummyMerger = StubRoutingMerger()
        let cloudOnly = StageModelSettings(speech: .realtime, localASR: .appleSpeech, convergence: .cloudOnly)
        let cloudOnlySource = StageModelRouting.prepareSession(
            settings: cloudOnly, environment: values, beforeSession: nil,
            mergerFactory: { _ in dummyMerger }
        )
        #expect((cloudOnlySource as? HybridWhisperTranscriber)?.merger == nil)

        let merged = StageModelSettings(speech: .realtime, localASR: .appleSpeech, convergence: .llmMerge)
        let mergedSource = StageModelRouting.prepareSession(
            settings: merged, environment: values, beforeSession: nil,
            mergerFactory: { _ in dummyMerger }
        )
        #expect((mergedSource as? HybridWhisperTranscriber)?.merger != nil)
    }

    @MainActor @Test func appleIntelligenceMergerFactoryGatesOnRuntimeAvailability() {
        var values = environment
        values["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-mai"
        let sdk = SDKHostConfiguration(
            storageLocations: SDKHostConfiguration.storageLocations(),
            logger: NoopVoxLogger(),
            telemetry: NoopVoxTelemetry(),
            credentials: SDKHostConfiguration.credentials(environment: values)
        )
        let appleMergeSettings = StageModelSettings(
            speech: .realtime,
            localASR: .appleSpeech,
            convergence: .llmMerge,
            refinement: .appleIntelligence
        )

        let unavailableAvailability = StageModelRouting.availability(
            environment: values,
            appleIntelligenceAvailable: { false }
        )
        #expect(!unavailableAvailability.appleIntelligenceAvailable)
        let unavailableFactory = StageModelRouting.makeMergerFactory(
            environment: values,
            availability: unavailableAvailability,
            sdk: sdk,
            azureFoundryConfigProvider: { _ in nil },
            appleIntelligenceAvailable: { false }
        )
        #expect(unavailableFactory(appleMergeSettings) == nil)
        let fallbackSource = StageModelRouting.prepareSession(
            settings: appleMergeSettings,
            environment: values,
            beforeSession: nil,
            sdk: sdk,
            mergerFactory: unavailableFactory
        )
        #expect((fallbackSource as? HybridWhisperTranscriber)?.merger == nil)

        let availableAvailability = StageModelRouting.availability(
            environment: values,
            appleIntelligenceAvailable: { true }
        )
        #expect(availableAvailability.appleIntelligenceAvailable)
        let availableFactory = StageModelRouting.makeMergerFactory(
            environment: values,
            availability: availableAvailability,
            sdk: sdk,
            azureFoundryConfigProvider: { _ in nil },
            appleIntelligenceAvailable: { true }
        )
        #expect(availableFactory(appleMergeSettings) != nil)
        let mergedSource = StageModelRouting.prepareSession(
            settings: appleMergeSettings,
            environment: values,
            beforeSession: nil,
            sdk: sdk,
            mergerFactory: availableFactory
        )
        #expect((mergedSource as? HybridWhisperTranscriber)?.merger != nil)
    }

    @MainActor @Test func unavailableTextConfigurationDoesNotBlockSpeechSetupOrUseWrongTextModel() async {
        let speech = StageModelRouting.prepareSession(settings: .init(), environment: [:], beforeSession: nil)
        #expect(speech is AppleSpeechTranscriber)
        let preset = StagePresetMapping.preset(settings: .init(), batchConfigured: false,
            realtimeConfigured: false, azureTextConfigured: false)
        let runner = RefineWorkflowRunner(preset: preset,
            configuration: WorkflowExecutionConfiguration(), azureTextConfigured: false)
        do {
            _ = try await runner.refine(.init(text: "synthetic input"))
            Issue.record("Unconfigured selected cloud model must not silently use Apple")
        } catch RefineWorkflowConfigurationError.unavailable {
        } catch {
            Issue.record("Unexpected configuration error: \(error)")
        }
    }

    @MainActor @Test func recordingChannelsOwnDifferentTextSnapshots() throws {
        let config = LLMProviderConfig(providerType: .azureFoundry, apiKey: Credential(rawValue: "fixture-key"),
                                       baseURL: URL(string: "https://example.invalid"), modelIdentifier: "fixture-text")
        let configuration = WorkflowExecutionConfiguration(azureFoundryConfig: config)
        let main = RefineWorkflowRunner(preset: .default, configuration: configuration, azureTextConfigured: true)
        let quick = RefineWorkflowRunner(preset: .default, configuration: configuration, azureTextConfigured: true)
        #expect(ObjectIdentifier(main) != ObjectIdentifier(quick))
        #expect(main.currentProviderType == .azureFoundry)
        quick.configure(preset: .appleSpeech, configuration: configuration, azureTextConfigured: true)
        #expect(main.currentProviderType == .azureFoundry)
        #expect(quick.currentProviderType == .appleIntelligence)
    }

    @MainActor @Test func unconfiguredTextModelNeverDisplaysInventedDeployment() {
        let missing = StageModelRouting.availability(environment: [:])
        #expect(!missing.textConfigured)
        #expect(missing.textModelName.isEmpty)
        var values = environment
        values["AZURE_FOUNDRY_MODEL"] = "fixture-explicit-model"
        #expect(StageModelRouting.availability(environment: values).textModelName == "fixture-explicit-model")
        values.removeValue(forKey: "AZURE_API_KEY")
        #expect(StageModelRouting.availability(environment: values).textModelName.isEmpty)
    }

    @MainActor @Test func stageSpeechSessionFactoryReusesSourceWhenSettingsUnchangedAndReplacesWhenChanged() async throws {
        let suiteName = "StageSpeechSessionFactoryTests.\(UUID())"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let store = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: suiteName)!)
        await store.setValue("appleSpeech", for: .speechModel)

        var seenSettings: [StageModelSettings] = []
        let sdk = SDKHostConfiguration(
            storageLocations: SDKHostConfiguration.storageLocations(),
            logger: NoopVoxLogger(),
            telemetry: NoopVoxTelemetry(),
            credentials: SDKHostConfiguration.credentials(environment: environment)
        )
        let factory = StageSpeechSessionFactory(
            environment: environment,
            preferences: store,
            sdk: sdk,
            beforeSession: { seenSettings.append($0) }
        )

        let first = try await factory.makeSource()
        let second = try await factory.makeSource()
        #expect(ObjectIdentifier(first as AnyObject) == ObjectIdentifier(second as AnyObject))
        #expect(seenSettings.count == 2)
        #expect(seenSettings.allSatisfy { $0.speech == .appleSpeech })

        await store.setValue("batch", for: .speechModel)
        let third = try await factory.makeSource()
        #expect(ObjectIdentifier(third as AnyObject) != ObjectIdentifier(first as AnyObject))
        #expect(seenSettings.count == 3)
        #expect(seenSettings.last?.speech == .batch)

        await store.setValue("realtime", for: .speechModel)
        await store.setValue("maiTranscribe2", for: .realtimeStreamModel)
        let fourth = try await factory.makeSource()
        #expect(ObjectIdentifier(fourth as AnyObject) != ObjectIdentifier(third as AnyObject))
        #expect(seenSettings.count == 4)
        #expect(seenSettings.last?.realtimeStreamModel == .maiTranscribe2)
    }

    @MainActor @Test func realtimeConfigDefaultsToAutoDetectLanguageAndRespectsUserToggle() async {
        var values = environment
        values["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = "fixture-gpt"

        let defaultSettings = StageModelSettings()
        #expect(defaultSettings.autoDetectLanguage == true)
        let autoConfig = LLMAppConfig.realtimeTranscriptionConfig(environment: values, settings: defaultSettings)
        #expect(autoConfig?.autoDetectLanguage == true)

        let lockedSettings = StageModelSettings(autoDetectLanguage: false)
        let lockedConfig = LLMAppConfig.realtimeTranscriptionConfig(environment: values, settings: lockedSettings)
        #expect(lockedConfig?.autoDetectLanguage == false)

        let suiteName = "RealtimeAutoDetectToggleTests.\(UUID())"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let store = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: suiteName)!)
        let loadedDefault = await StageModelSettings.load(from: store)
        #expect(loadedDefault.autoDetectLanguage == true)

        await store.setValue(false, for: .speechAutoDetectLanguageEnabled)
        let loadedDisabled = await StageModelSettings.load(from: store)
        #expect(loadedDisabled.autoDetectLanguage == false)
    }

    @MainActor @Test func volcengineCredentialPriorityIsEnvOverKeychainOverPrivateFile() throws {
        let store = InMemoryVolcengineCredentialStore()
        let privateFileEnv: [String: String] = [
            "VOLCENGINE_APP_ID": "file-app-id",
            "VOLCENGINE_ACCESS_TOKEN": "file-token",
            "VOLCENGINE_RESOURCE_ID": "volc.bigasr.sauc"
        ]
        // 仅 privateFile 时命中 .privateFile
        let fromFile = LLMAppConfig.resolvedVolcengineCredentials(
            environment: [:],
            privateFileEnvironment: privateFileEnv,
            credentialStore: store
        )
        #expect(fromFile.source == .privateFile)
        #expect(fromFile.credentials?.appID == "file-app-id")
        #expect(fromFile.credentials?.effectiveResourceID == "volc.bigasr.sauc")

        // Keychain 存在时覆盖 privateFile
        try store.save(VolcengineCredentials(appID: "keychain-app-id", accessToken: "keychain-token"))
        let fromKeychain = LLMAppConfig.resolvedVolcengineCredentials(
            environment: [:],
            privateFileEnvironment: privateFileEnv,
            credentialStore: store
        )
        #expect(fromKeychain.source == .keychain)
        #expect(fromKeychain.credentials?.appID == "keychain-app-id")
        #expect(fromKeychain.credentials?.effectiveResourceID == VolcengineSAUCConfiguration.defaultResourceID)
        #expect(fromKeychain.credentials?.effectiveEndpoint == VolcengineSAUCConfiguration.defaultEndpoint.absoluteString)

        // 环境变量存在时最高优先级覆盖 Keychain 与 privateFile
        let fromEnv = LLMAppConfig.resolvedVolcengineCredentials(
            environment: [
                "VOLCENGINE_APP_ID": "env-app-id",
                "VOLCENGINE_ACCESS_TOKEN": "env-token",
                "VOLCENGINE_SAUC_ENDPOINT": VolcengineSAUCConfiguration.legacyBigmodelEndpoint.absoluteString
            ],
            privateFileEnvironment: privateFileEnv,
            credentialStore: store
        )
        #expect(fromEnv.source == .environment)
        #expect(fromEnv.credentials?.appID == "env-app-id")
        #expect(fromEnv.credentials?.effectiveEndpoint == VolcengineSAUCConfiguration.legacyBigmodelEndpoint.absoluteString)
    }

    @MainActor @Test func volcengineSeedASRRoutesWithoutAzureBatchAndHonorsCloudHotwordsOptIn() async throws {
        let store = InMemoryVolcengineCredentialStore()
        try store.save(VolcengineCredentials(appID: "fixture-app-1234", accessToken: "fixture-token-5678"))

        // 零 Azure 凭据下，豆包仍判定 realtime 就绪，不错误回退 AppleSpeech
        let settings = StageModelSettings(
            speech: .realtime,
            convergence: .cloudOnly,
            realtimeStreamModel: .volcengineSeedASR,
            autoDetectLanguage: true
        )
        let availability = StageModelRouting.availability(environment: [:], credentialStore: store)
        #expect(!availability.batchConfigured)
        #expect(availability.volcengineConfigured)
        #expect(availability.volcengineCredentialSource == .keychain)
        #expect(StageModelRouting.resolvedSpeechModel(settings: settings, environment: [:], credentialStore: store) == .realtime)

        // 共享词表热词严格受 voiceDictionaryCloudHotwordsEnabled opt-in 门控
        let entry = VoiceDictionaryEntry.hotword(
            phrase: "Seed-ASR",
            aliases: ["豆包", "火山语音"]
        )
        let hintsProvider = VoiceDictionaryHintsProvider(
            initialEntries: [entry],
            cloudHotwordsEnabled: false,
            isCloudChannel: true
        )
        #expect(hintsProvider.currentRecognitionHints().hotwords.isEmpty)
        #expect(!hintsProvider.onDeviceView().currentRecognitionHints().hotwords.isEmpty)

        let source = StageModelRouting.prepareSession(
            settings: settings,
            environment: [:],
            beforeSession: nil,
            hintsProvider: hintsProvider,
            onDeviceHintsProvider: hintsProvider.onDeviceView(),
            credentialStore: store
        )
        #expect(source is VolcengineHybridTranscriber)

        // 开启云端热词 opt-in 后，云端 hintsProvider 实时输出词表热词
        hintsProvider.updateCloudHotwordsEnabled(true)
        #expect(hintsProvider.currentRecognitionHints().hotwords.map { $0.phrase } == ["Seed-ASR"])

        // 保存新凭据后，StageSpeechSessionFactory 下一次录音自动重建以立即生效，无需重启
        let suiteName = "VolcengineLiveReloadTests.\(UUID())"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let prefStore = UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: suiteName)!)
        await prefStore.setValue(SpeechModelSelection.realtime.rawValue, for: .speechModel)
        await prefStore.setValue(RealtimeStreamModelKind.volcengineSeedASR.rawValue, for: .realtimeStreamModel)
        let sdk = SDKHostConfiguration(
            storageLocations: SDKHostConfiguration.storageLocations(),
            logger: NoopVoxLogger(),
            telemetry: NoopVoxTelemetry(),
            credentials: SDKHostConfiguration.credentials(environment: [:])
        )
        let factory = StageSpeechSessionFactory(
            environment: [:],
            preferences: prefStore,
            sdk: sdk,
            hintsProvider: hintsProvider,
            onDeviceHintsProvider: hintsProvider.onDeviceView(),
            credentialStore: store,
            beforeSession: nil
        )
        let first = try await factory.makeSource()
        #expect(first is VolcengineHybridTranscriber)

        try store.save(VolcengineCredentials(appID: "fixture-app-9999", accessToken: "fixture-token-9999"))
        let second = try await factory.makeSource()
        #expect(second is VolcengineHybridTranscriber)
        #expect(ObjectIdentifier(first as AnyObject) != ObjectIdentifier(second as AnyObject))

        try store.clear()
        let fallback = try await factory.makeSource()
        #expect(fallback is AppleSpeechTranscriber)
    }

    @MainActor @Test func openAICompatibleCredentialPriorityAndLiveReloadWithoutAPIKey() throws {
        let store = InMemoryOpenAICompatibleLLMCredentialStore()
        let privateFileEnv: [String: String] = [
            "VOX_OPENAI_COMPATIBLE_BASE_URL": "http://127.0.0.1:11434/v1",
            "VOX_OPENAI_COMPATIBLE_MODEL": "file-model"
        ]

        // 仅 privateFile 时命中 .privateFile，无 API Key 依然有效
        let fromFile = LLMAppConfig.resolvedOpenAICompatibleCredentials(
            environment: [:],
            privateFileEnvironment: privateFileEnv,
            credentialStore: store
        )
        #expect(fromFile.source == .privateFile)
        #expect(fromFile.credentials?.model == "file-model")
        let fileConfig = LLMAppConfig.openAICompatibleLLMConfig(
            environment: [:],
            privateFileEnvironment: privateFileEnv,
            credentialStore: store
        )
        #expect(fileConfig?.isValid == true)
        #expect(fileConfig?.isLoopbackEndpoint == true)
        #expect(fileConfig?.effectiveAPIKey == nil)

        // Keychain 覆盖 privateFile
        try store.save(OpenAICompatibleLLMCredentials(
            baseURL: "http://localhost:1234/v1",
            model: "keychain-model",
            apiKey: ""
        ))
        let fromKeychain = LLMAppConfig.resolvedOpenAICompatibleCredentials(
            environment: [:],
            privateFileEnvironment: privateFileEnv,
            credentialStore: store
        )
        #expect(fromKeychain.source == .keychain)
        #expect(fromKeychain.credentials?.model == "keychain-model")
        #expect(fromKeychain.credentials?.isLoopbackEndpoint == true)

        // 环境变量最高优先级覆盖 Keychain 与 privateFile
        let fromEnv = LLMAppConfig.resolvedOpenAICompatibleCredentials(
            environment: [
                "VOX_OPENAI_COMPATIBLE_BASE_URL": "https://gateway.example.invalid/v1",
                "VOX_OPENAI_COMPATIBLE_MODEL": "env-model",
                "VOX_OPENAI_COMPATIBLE_API_KEY": "env-secret-key"
            ],
            privateFileEnvironment: privateFileEnv,
            credentialStore: store
        )
        #expect(fromEnv.source == .environment)
        #expect(fromEnv.credentials?.model == "env-model")
        #expect(fromEnv.credentials?.isLoopbackEndpoint == false)
        #expect(fromEnv.credentials?.hasAPIKey == true)

        // 非法公网明文 HTTP 环境变量不被接受
        let rejected = LLMAppConfig.openAICompatibleLLMConfig(
            environment: [
                "VOX_OPENAI_COMPATIBLE_BASE_URL": "http://public.example.invalid/v1",
                "VOX_OPENAI_COMPATIBLE_MODEL": "bad-model"
            ],
            privateFileEnvironment: [:],
            credentialStore: InMemoryOpenAICompatibleLLMCredentialStore()
        )
        #expect(rejected == nil)

        // StageModelRouting.availability 暴露非敏感状态，不含明文 API Key
        let availability = StageModelRouting.availability(
            environment: [:],
            openAICompatibleCredentialStore: store
        )
        #expect(availability.openAICompatibleConfigured)
        #expect(availability.openAICompatibleIsLoopback)
        #expect(availability.openAICompatibleCredentialSource == .keychain)
        #expect(availability.openAICompatibleModel == "keychain-model")
    }

    @MainActor @Test func openAICompatibleMergerFactoryCreatesMergerWhenConfiguredAndNilWhenMissing() {
        let sdk = SDKHostConfiguration(
            storageLocations: SDKHostConfiguration.storageLocations(),
            logger: NoopVoxLogger(),
            telemetry: NoopVoxTelemetry(),
            credentials: SDKHostConfiguration.credentials(environment: [:])
        )
        let settings = StageModelSettings(
            speech: .realtime,
            convergence: .llmMerge,
            refinement: .openAICompatible
        )
        let missingFactory = StageModelRouting.makeMergerFactory(
            environment: [:],
            availability: ModelSettingsAvailability(),
            sdk: sdk,
            azureFoundryConfigProvider: { _ in nil },
            openAICompatibleConfigProvider: { _ in nil }
        )
        #expect(missingFactory(settings) == nil)

        let validConfig = OpenAICompatibleLLMConfig(
            baseURL: URL(string: "http://127.0.0.1:11434/v1")!,
            model: "qwen3:4b"
        )
        let readyFactory = StageModelRouting.makeMergerFactory(
            environment: [:],
            availability: ModelSettingsAvailability(openAICompatibleConfigured: true, openAICompatibleIsLoopback: true),
            sdk: sdk,
            azureFoundryConfigProvider: { _ in nil },
            openAICompatibleConfigProvider: { _ in validConfig }
        )
        #expect(readyFactory(settings) != nil)
    }
}

private struct StubRoutingMerger: TranscriptionMerger {
    func merge(appleSpeech: String, whisper: String) async throws -> String { whisper }
}
import VoxRefine
