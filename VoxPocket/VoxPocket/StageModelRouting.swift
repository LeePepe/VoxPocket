import Foundation
import VoxCore
import VoxKitBridge
import VoxLLM
import VoxWorkflow
import Preferences
import VoxSpeech
import VoxSpeechWhisperKit

/// App 组合根将非敏感偏好映射到已有适配器；每次录音捕获一次选择。
@MainActor
enum StageModelRouting {
    typealias MergerFactory = @MainActor @Sendable (StageModelSettings) -> (any TranscriptionMerger)?
    typealias AppleIntelligenceAvailabilityCheck = @Sendable () -> Bool

    nonisolated static func defaultAppleIntelligenceAvailable() -> Bool {
        AppleIntelligenceProvider().isAvailable
    }

    static func makeTranscriber(
        environment: [String: String], preferences: any PreferencesStore, sdk: SDKHostConfiguration,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        onDeviceHintsProvider: (any RecognitionHintsProviding)? = nil,
        credentialStore: (any VolcengineCredentialStore)? = nil,
        beforeSession: (@MainActor @Sendable (StageModelSettings) -> Void)? = nil,
        mergerFactory: MergerFactory? = nil
    ) -> any SpeechSessionSource {
        let localHints = onDeviceHintsProvider ?? hintsProvider
        return DefaultSelectableTranscriptionCoordinator(
            permissionCoordinator: AppleSpeechTranscriber(
                logger: sdk.logger,
                hintsProvider: localHints,
                storageLocations: sdk.storageLocations
            ),
            factory: StageSpeechSessionFactory(
                environment: environment,
                preferences: preferences,
                sdk: sdk,
                hintsProvider: hintsProvider,
                onDeviceHintsProvider: localHints,
                credentialStore: credentialStore,
                beforeSession: beforeSession,
                mergerFactory: mergerFactory
            )
        )
    }

    static func prepareSession(
        settings: StageModelSettings,
        environment: [String: String],
        beforeSession: (@MainActor @Sendable (StageModelSettings) -> Void)?,
        sdk: SDKHostConfiguration? = nil,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        onDeviceHintsProvider: (any RecognitionHintsProviding)? = nil,
        credentialStore: (any VolcengineCredentialStore)? = nil,
        mergerFactory: MergerFactory? = nil
    ) -> any SpeechSessionSource {
        let sdk = sdk ?? defaultSDK(environment: environment)
        let localHints = onDeviceHintsProvider ?? hintsProvider
        beforeSession?(settings)
        let availability = availability(environment: environment, credentialStore: credentialStore)
        let effectiveStreamModel = settings.effectiveRealtimeStreamModel(
            gptDefault: availability.gptRealtimeDeployment,
            maiDefault: availability.maiRealtimeDeployment,
            volcengineConfigured: availability.volcengineConfigured
        )
        var effectiveSettings = settings
        effectiveSettings.realtimeStreamModel = effectiveStreamModel
        let volcengineConfig = LLMAppConfig.volcengineRealtimeTranscriptionConfig(
            environment: environment,
            credentialStore: credentialStore,
            autoDetectLanguage: settings.autoDetectLanguage
        )
        let realtimeConfigured = LLMAppConfig.realtimeTranscriptionConfig(
            environment: environment, settings: effectiveSettings) != nil
        let preset = StagePresetMapping.preset(
            settings: effectiveSettings,
            batchConfigured: availability.batchConfigured,
            realtimeConfigured: realtimeConfigured,
            azureTextConfigured: availability.textConfigured,
            volcengineConfigured: volcengineConfig != nil
        )
        // 豆包 Seed-ASR 路径完全不依赖 Azure Batch 凭据；热词受 hintsProvider（voiceDictionaryCloudHotwordsEnabled opt-in）门控。
        if settings.convergence != .localOnly,
           preset.speech.nodes.contains(where: { $0.kind == .speechVolcengineRealtime }),
           let volcengineConfig {
            let merger = settings.convergence == .llmMerge ? mergerFactory?(settings) : nil
            return VolcengineHybridTranscriber(
                config: volcengineConfig,
                enableAppleSpeechFallback: true,
                logger: sdk.logger,
                merger: merger,
                hintsProvider: hintsProvider,
                storageLocations: sdk.storageLocations
            )
        }
        guard settings.convergence != .localOnly,
              preset.speech.nodes.contains(where: { $0.kind == .speechAzureBatch }),
              let batch = LLMAppConfig.transcriptionConfig(environment: environment) else {
            return makeLocalSource(
                localASR: settings.localASR,
                autoDetectLanguage: settings.autoDetectLanguage,
                hintsProvider: localHints,
                sdk: sdk
            )
        }
        let realtime = preset.speech.nodes.contains(where: { $0.kind == .speechAzureRealtime })
            ? LLMAppConfig.realtimeTranscriptionConfig(environment: environment, settings: effectiveSettings)
            : nil
        let merger = settings.convergence == .llmMerge ? mergerFactory?(settings) : nil
        // VoxKit 0.2.1's HybridWhisperTranscriber fixes its local preview & runtime-failure fallback
        // track to Apple Speech; settings.localASR == .whisperKit only takes effect in .localOnly or
        // unconfigured-cloud paths (surfaced explicitly in Settings speechStatus and spec 014).
        return HybridWhisperTranscriber(
            whisperConfig: batch,
            realtimeConfig: realtime,
            logger: sdk.logger,
            merger: merger,
            hintsProvider: hintsProvider,
            storageLocations: sdk.storageLocations
        )
    }

    private static func makeLocalSource(
        localASR: LocalASRSelection,
        autoDetectLanguage: Bool,
        hintsProvider: any RecognitionHintsProviding,
        sdk: SDKHostConfiguration
    ) -> any SpeechSessionSource {
        switch localASR {
        case .appleSpeech:
            return AppleSpeechTranscriber(
                logger: sdk.logger,
                hintsProvider: hintsProvider,
                storageLocations: sdk.storageLocations
            )
        case .whisperKit:
            return HybridLocalWhisperTranscriber(
                config: LocalWhisperKitConfig(preloadOnStart: false, autoDetectLanguage: autoDetectLanguage),
                logger: sdk.logger,
                hintsProvider: hintsProvider,
                storageLocations: sdk.storageLocations
            )
        }
    }

    private static func defaultSDK(environment: [String: String]) -> SDKHostConfiguration {
        SDKHostConfiguration(storageLocations: SDKHostConfiguration.storageLocations(),
            logger: NoopVoxLogger(), telemetry: NoopVoxTelemetry(),
            credentials: SDKHostConfiguration.credentials(environment: environment))
    }

    static func resolvedSpeechModel(
        settings: StageModelSettings,
        environment: [String: String],
        credentialStore: (any VolcengineCredentialStore)? = nil
    ) -> SpeechModelSelection {
        guard settings.convergence != .localOnly,
              settings.speech != .appleSpeech else { return .appleSpeech }
        let availability = availability(environment: environment, credentialStore: credentialStore)
        let effectiveStreamModel = settings.effectiveRealtimeStreamModel(
            gptDefault: availability.gptRealtimeDeployment,
            maiDefault: availability.maiRealtimeDeployment,
            volcengineConfigured: availability.volcengineConfigured
        )
        if settings.speech == .realtime,
           effectiveStreamModel == .volcengineSeedASR,
           availability.volcengineConfigured {
            return .realtime
        }
        guard availability.batchConfigured else { return .appleSpeech }
        if settings.speech == .realtime,
           LLMAppConfig.realtimeTranscriptionConfig(environment: environment, settings: settings) != nil {
            return .realtime
        }
        return .batch
    }

    static func availability(
        environment: [String: String],
        credentialStore: (any VolcengineCredentialStore)? = nil,
        openAICompatibleCredentialStore: (any OpenAICompatibleLLMCredentialStore)? = nil,
        appleIntelligenceAvailable: AppleIntelligenceAvailabilityCheck = defaultAppleIntelligenceAvailable
    ) -> ModelSettingsAvailability {
        let hasRealtimeCredentials = LLMAppConfig.realtimeTranscriptionConfig(environment: environment,
                                                                             deploymentOverride: "validation") != nil
        let textKey = LLMAppConfig.refinementAPIKey(environment: environment)
        let textConfigured = textKey != nil && LLMAppConfig.azureEndpoint(environment: environment) != nil
        let resolvedVolcengine = LLMAppConfig.resolvedVolcengineCredentials(
            environment: environment,
            credentialStore: credentialStore
        )
        let volcengineConfig = LLMAppConfig.volcengineRealtimeTranscriptionConfig(
            environment: environment,
            credentialStore: credentialStore
        )
        let volcengineConfigured = volcengineConfig != nil
        let volcengineSource: VolcengineCredentialSource = volcengineConfigured ? resolvedVolcengine.source : .none
        let resolvedOpenAICompatible = LLMAppConfig.resolvedOpenAICompatibleCredentials(
            environment: environment,
            credentialStore: openAICompatibleCredentialStore
        )
        let openAICompatibleConfig = LLMAppConfig.openAICompatibleLLMConfig(
            environment: environment,
            credentialStore: openAICompatibleCredentialStore
        )
        let openAICompatibleConfigured = openAICompatibleConfig != nil
        let openAICompatibleSource: OpenAICompatibleLLMCredentialSource = openAICompatibleConfigured
            ? resolvedOpenAICompatible.source
            : .none
        return ModelSettingsAvailability(
            batchConfigured: LLMAppConfig.transcriptionConfig(environment: environment) != nil,
            realtimeCredentialsConfigured: hasRealtimeCredentials,
            realtimeDeployment: environment["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"] ?? "",
            textConfigured: textConfigured,
            textModelName: textConfigured ? environment["AZURE_FOUNDRY_MODEL"] ?? "默认文本模型" : "",
            gptRealtimeDeployment: environment["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"] ?? "",
            maiRealtimeDeployment: environment["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"] ?? "",
            appleIntelligenceAvailable: appleIntelligenceAvailable(),
            volcengineConfigured: volcengineConfigured,
            volcengineCredentialSource: volcengineSource,
            volcengineMaskedAppID: volcengineConfigured ? (resolvedVolcengine.credentials?.maskedAppID ?? "") : "",
            volcengineResourceID: resolvedVolcengine.credentials?.resourceID ?? "",
            volcengineEndpoint: resolvedVolcengine.credentials?.endpoint ?? "",
            openAICompatibleConfigured: openAICompatibleConfigured,
            openAICompatibleIsLoopback: openAICompatibleConfig?.isLoopbackEndpoint ?? false,
            openAICompatibleCredentialSource: openAICompatibleSource,
            openAICompatibleBaseURL: resolvedOpenAICompatible.credentials?.baseURL ?? "",
            openAICompatibleModel: resolvedOpenAICompatible.credentials?.model ?? "",
            openAICompatibleHasAPIKey: resolvedOpenAICompatible.credentials?.hasAPIKey ?? false
        )
    }

    /// 构造受运行时可用性门控的 LLMTranscriptionMerger 工厂；
    /// 任一所选文本模型（Azure Foundry / OpenAI 兼容网关 / Apple Intelligence）不可用时返回 `nil`，安全回退仅用云端。
    static func makeMergerFactory(
        environment: [String: String],
        availability: ModelSettingsAvailability,
        sdk: SDKHostConfiguration,
        azureFoundryConfigProvider: @escaping @MainActor @Sendable ([String: String]) -> LLMProviderConfig?,
        openAICompatibleConfigProvider: (@MainActor @Sendable ([String: String]) -> OpenAICompatibleLLMConfig?)? = nil,
        appleIntelligenceAvailable: @escaping AppleIntelligenceAvailabilityCheck = defaultAppleIntelligenceAvailable
    ) -> MergerFactory {
        { settings in
            switch settings.refinement {
            case .azureFoundry:
                guard availability.textConfigured,
                      let config = azureFoundryConfigProvider(environment) else {
                    return nil
                }
                return LLMTranscriptionMerger(
                    provider: AzureFoundryProvider(config: config, logger: sdk.logger),
                    logger: sdk.logger
                )
            case .openAICompatible:
                let config = openAICompatibleConfigProvider?(environment)
                    ?? LLMAppConfig.openAICompatibleLLMConfig(environment: environment)
                guard let config, config.isValid else {
                    return nil
                }
                return LLMTranscriptionMerger(
                    provider: OpenAICompatibleLLMProvider(config: config, logger: sdk.logger),
                    logger: sdk.logger
                )
            case .appleIntelligence:
                guard appleIntelligenceAvailable() else {
                    return nil
                }
                let provider = AppleIntelligenceProvider(logger: sdk.logger)
                return LLMTranscriptionMerger(
                    provider: provider,
                    logger: sdk.logger
                )
            }
        }
    }
}

internal final class StageSpeechSessionFactory: SpeechSessionFactory, @unchecked Sendable {
    let environment: [String: String]
    let preferences: any PreferencesStore
    let sdk: SDKHostConfiguration
    let hintsProvider: any RecognitionHintsProviding
    let onDeviceHintsProvider: any RecognitionHintsProviding
    let credentialStore: (any VolcengineCredentialStore)?
    let beforeSession: (@MainActor @Sendable (StageModelSettings) -> Void)?
    let mergerFactory: StageModelRouting.MergerFactory?
    @MainActor private var cachedSettings: StageModelSettings?
    @MainActor private var cachedVolcengineConfig: VolcengineRealtimeTranscriptionConfig?
    @MainActor private var cachedOpenAICompatibleConfig: OpenAICompatibleLLMConfig?
    @MainActor private var cachedSource: (any SpeechSessionSource)?

    @MainActor
    init(
        environment: [String: String],
        preferences: any PreferencesStore,
        sdk: SDKHostConfiguration,
        hintsProvider: any RecognitionHintsProviding = StaticRecognitionHintsProvider(),
        onDeviceHintsProvider: (any RecognitionHintsProviding)? = nil,
        credentialStore: (any VolcengineCredentialStore)? = nil,
        beforeSession: (@MainActor @Sendable (StageModelSettings) -> Void)?,
        mergerFactory: StageModelRouting.MergerFactory? = nil
    ) {
        self.environment = environment
        self.preferences = preferences
        self.sdk = sdk
        self.hintsProvider = hintsProvider
        let resolvedOnDevice = onDeviceHintsProvider ?? hintsProvider
        self.onDeviceHintsProvider = resolvedOnDevice
        self.credentialStore = credentialStore
        self.beforeSession = beforeSession
        self.mergerFactory = mergerFactory
        let initial = LLMAppConfig.initialStageModelSettings
        self.cachedSettings = initial
        self.cachedVolcengineConfig = LLMAppConfig.volcengineRealtimeTranscriptionConfig(
            environment: environment,
            credentialStore: credentialStore,
            autoDetectLanguage: initial.autoDetectLanguage
        )
        self.cachedOpenAICompatibleConfig = LLMAppConfig.openAICompatibleLLMConfig(environment: environment)
        self.cachedSource = StageModelRouting.prepareSession(
            settings: initial,
            environment: environment,
            beforeSession: nil,
            sdk: sdk,
            hintsProvider: hintsProvider,
            onDeviceHintsProvider: resolvedOnDevice,
            credentialStore: credentialStore,
            mergerFactory: mergerFactory
        )
    }

    func makeSource() async throws -> any SpeechSessionSource {
        let settings = await StageModelSettings.load(from: preferences)
        await LLMAppConfig.refreshVolcengineCredentialsCache(credentialStore: credentialStore)
        await LLMAppConfig.refreshOpenAICompatibleCredentialsCache()
        return try await MainActor.run {
            try Task.checkCancellation()
            let latestVolcengine = LLMAppConfig.volcengineRealtimeTranscriptionConfig(
                environment: environment,
                credentialStore: credentialStore,
                autoDetectLanguage: settings.autoDetectLanguage
            )
            let latestOpenAICompatible = LLMAppConfig.openAICompatibleLLMConfig(environment: environment)
            if cachedSettings == settings,
               cachedVolcengineConfig == latestVolcengine,
               cachedOpenAICompatibleConfig == latestOpenAICompatible,
               let cachedSource {
                beforeSession?(settings)
                return cachedSource
            }
            let created = StageModelRouting.prepareSession(
                settings: settings,
                environment: environment,
                beforeSession: beforeSession,
                sdk: sdk,
                hintsProvider: hintsProvider,
                onDeviceHintsProvider: onDeviceHintsProvider,
                credentialStore: credentialStore,
                mergerFactory: mergerFactory
            )
            cachedSettings = settings
            cachedVolcengineConfig = latestVolcengine
            cachedOpenAICompatibleConfig = latestOpenAICompatible
            cachedSource = created
            return created
        }
    }
}
