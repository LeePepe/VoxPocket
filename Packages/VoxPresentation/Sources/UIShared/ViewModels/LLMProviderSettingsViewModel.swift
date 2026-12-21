import Foundation
import Preferences

public enum LLMProviderSelection: String, CaseIterable, Codable, Sendable {
    case appleIntelligence
    case azureFoundry
    case openAICompatible

    public var displayName: String {
        switch self {
        case .appleIntelligence:
            return "Apple Intelligence"
        case .azureFoundry:
            return "Azure Foundry"
        case .openAICompatible:
            return "本地 / OpenAI 兼容网关"
        }
    }
}

/// 本地 / 自定义 OpenAI-compatible 网关配置与可选 API Key UI 动作契约，由 App 壳注入异步设备本地 Keychain 保存/清除与可用性刷新。
public struct OpenAICompatibleCredentialsActions: Sendable {
    public let save: @Sendable (OpenAICompatibleLLMCredentials) async throws -> ModelSettingsAvailability
    public let clear: @Sendable () async throws -> ModelSettingsAvailability
    public let refreshAvailability: @Sendable () async -> ModelSettingsAvailability

    public init(
        save: @escaping @Sendable (OpenAICompatibleLLMCredentials) async throws -> ModelSettingsAvailability,
        clear: @escaping @Sendable () async throws -> ModelSettingsAvailability,
        refreshAvailability: @escaping @Sendable () async -> ModelSettingsAvailability
    ) {
        self.save = save
        self.clear = clear
        self.refreshAvailability = refreshAvailability
    }

    public static func backed(
        by store: any OpenAICompatibleLLMCredentialStore,
        baseAvailability: @escaping @MainActor @Sendable (OpenAICompatibleLLMCredentials?) -> ModelSettingsAvailability
    ) -> OpenAICompatibleCredentialsActions {
        OpenAICompatibleCredentialsActions(
            save: { credentials in
                try await store.saveAsync(credentials)
                let loaded = await store.loadAsync()
                return await MainActor.run {
                    NotificationCenter.default.post(name: PreferencesNotification.openAICompatibleCredentialsDidChange, object: nil)
                    return baseAvailability(loaded)
                }
            },
            clear: {
                try await store.clearAsync()
                let loaded = await store.loadAsync()
                return await MainActor.run {
                    NotificationCenter.default.post(name: PreferencesNotification.openAICompatibleCredentialsDidChange, object: nil)
                    return baseAvailability(loaded)
                }
            },
            refreshAvailability: {
                let loaded = await store.loadAsync()
                return await MainActor.run {
                    baseAvailability(loaded)
                }
            }
        )
    }
}

/// 豆包 / 火山引擎凭据 UI 动作契约，由 App 壳注入异步设备本地 Keychain 保存/清除与可用性刷新（所有 Keychain I/O 均在非主线程执行）。
public struct VolcengineCredentialsActions: Sendable {
    public let save: @Sendable (VolcengineCredentials) async throws -> ModelSettingsAvailability
    public let clear: @Sendable () async throws -> ModelSettingsAvailability
    public let refreshAvailability: @Sendable () async -> ModelSettingsAvailability

    public init(
        save: @escaping @Sendable (VolcengineCredentials) async throws -> ModelSettingsAvailability,
        clear: @escaping @Sendable () async throws -> ModelSettingsAvailability,
        refreshAvailability: @escaping @Sendable () async -> ModelSettingsAvailability
    ) {
        self.save = save
        self.clear = clear
        self.refreshAvailability = refreshAvailability
    }

    public static func backed(
        by store: any VolcengineCredentialStore,
        baseAvailability: @escaping @MainActor @Sendable (VolcengineCredentials?) -> ModelSettingsAvailability
    ) -> VolcengineCredentialsActions {
        VolcengineCredentialsActions(
            save: { credentials in
                try await store.saveAsync(credentials)
                let loaded = await store.loadAsync()
                return await MainActor.run {
                    NotificationCenter.default.post(name: PreferencesNotification.volcengineCredentialsDidChange, object: nil)
                    return baseAvailability(loaded)
                }
            },
            clear: {
                try await store.clearAsync()
                let loaded = await store.loadAsync()
                return await MainActor.run {
                    NotificationCenter.default.post(name: PreferencesNotification.volcengineCredentialsDidChange, object: nil)
                    return baseAvailability(loaded)
                }
            },
            refreshAvailability: {
                let loaded = await store.loadAsync()
                return await MainActor.run {
                    baseAvailability(loaded)
                }
            }
        )
    }
}

@MainActor
public final class LLMProviderSettingsViewModel: ObservableObject {
    @Published public var selectedProvider: LLMProviderSelection = .azureFoundry
    @Published public var skipContentAnalysis: Bool = true
    @Published public var refinementEnabled: Bool = true
    @Published public private(set) var speechModel: SpeechModelSelection = .realtime
    @Published public private(set) var localASR: LocalASRSelection = .appleSpeech
    @Published public private(set) var convergenceStrategy: ConvergenceStrategy = .cloudOnly
    @Published public private(set) var intentModel: TextModelSelection = .appleIntelligence
    @Published public private(set) var toneModel: TextModelSelection = .appleIntelligence
    @Published public private(set) var realtimeStreamModel: RealtimeStreamModelKind = .maiTranscribe2
    @Published public var realtimeDeploymentDraft = ""
    @Published public var gptRealtimeDeploymentDraft = ""
    @Published public var maiRealtimeDeploymentDraft = ""
    @Published public private(set) var deploymentMessage: String?
    @Published public var volcengineAppIDDraft = ""
    @Published public var volcengineAccessTokenDraft = ""
    @Published public var volcengineResourceIDDraft = ""
    @Published public var volcengineEndpointDraft = ""
    @Published public private(set) var volcengineStatusMessage: String?
    @Published public private(set) var volcengineStatusIsError: Bool = false
    @Published public private(set) var isMutatingVolcengineCredentials: Bool = false
    @Published public var openAICompatibleBaseURLDraft = ""
    @Published public var openAICompatibleModelDraft = ""
    @Published public var openAICompatibleAPIKeyDraft = ""
    @Published public private(set) var openAICompatibleStatusMessage: String?
    @Published public private(set) var openAICompatibleStatusIsError: Bool = false
    @Published public private(set) var isMutatingOpenAICompatibleCredentials: Bool = false
    @Published public private(set) var availability: ModelSettingsAvailability
    private var savedRealtimeDeployment = ""
    private var savedGPTRealtimeDeployment = ""
    private var savedMAIRealtimeDeployment = ""
    private var hasExplicitStreamModel = false

    private let preferences: UserDefaultsPreferencesStore
    private let volcengineActions: VolcengineCredentialsActions?
    private let openAICompatibleActions: OpenAICompatibleCredentialsActions?

    public init(preferences: UserDefaultsPreferencesStore = .shared,
                availability: ModelSettingsAvailability = .init(),
                volcengineActions: VolcengineCredentialsActions? = nil,
                openAICompatibleActions: OpenAICompatibleCredentialsActions? = nil) {
        self.preferences = preferences
        self.availability = availability
        self.volcengineActions = volcengineActions
        self.openAICompatibleActions = openAICompatibleActions
        self.volcengineResourceIDDraft = availability.volcengineResourceID
        self.volcengineEndpointDraft = availability.volcengineEndpoint
        self.openAICompatibleBaseURLDraft = availability.openAICompatibleBaseURL
        self.openAICompatibleModelDraft = availability.openAICompatibleModel
    }

    public func load() async {
        if let volcengineActions {
            availability = await volcengineActions.refreshAvailability()
        }
        if let openAICompatibleActions {
            availability = await openAICompatibleActions.refreshAvailability()
        }
        let stored: String = await preferences.getValue(
            for: .llmProvider,
            default: LLMProviderSelection.azureFoundry.rawValue
        )
        selectedProvider = LLMProviderSelection(rawValue: stored) ?? .azureFoundry
        skipContentAnalysis = true
        let stages = await StageModelSettings.load(from: preferences)
        speechModel = stages.speech
        localASR = stages.localASR
        convergenceStrategy = stages.convergence
        refinementEnabled = stages.refinementEnabled
        intentModel = stages.intent
        toneModel = stages.tone
        let editingLegacy = realtimeDeploymentDraft != savedRealtimeDeployment
        let editingGPT = gptRealtimeDeploymentDraft != savedGPTRealtimeDeployment
        let editingMAI = maiRealtimeDeploymentDraft != savedMAIRealtimeDeployment
        savedRealtimeDeployment = stages.realtimeDeployment
        savedGPTRealtimeDeployment = stages.gptRealtimeDeployment
        savedMAIRealtimeDeployment = stages.maiRealtimeDeployment
        hasExplicitStreamModel = stages.hasExplicitRealtimeStreamModel
        if !editingLegacy { realtimeDeploymentDraft = stages.realtimeDeployment }
        if !editingGPT { gptRealtimeDeploymentDraft = stages.gptRealtimeDeployment }
        if !editingMAI { maiRealtimeDeploymentDraft = stages.maiRealtimeDeployment }
        if volcengineResourceIDDraft.isEmpty && !availability.volcengineResourceID.isEmpty {
            volcengineResourceIDDraft = availability.volcengineResourceID
        }
        if volcengineEndpointDraft.isEmpty && !availability.volcengineEndpoint.isEmpty {
            volcengineEndpointDraft = availability.volcengineEndpoint
        }
        if openAICompatibleBaseURLDraft.isEmpty && !availability.openAICompatibleBaseURL.isEmpty {
            openAICompatibleBaseURLDraft = availability.openAICompatibleBaseURL
        }
        if openAICompatibleModelDraft.isEmpty && !availability.openAICompatibleModel.isEmpty {
            openAICompatibleModelDraft = availability.openAICompatibleModel
        }
        realtimeStreamModel = stages.effectiveRealtimeStreamModel(
            gptDefault: availability.gptRealtimeDeployment,
            maiDefault: availability.maiRealtimeDeployment,
            volcengineConfigured: availability.volcengineConfigured
        )
    }

    public var cloudModelLabel: String {
        availability.textModelName.isEmpty ? "Azure · 未配置模型" : "\(availability.textModelName) · Azure"
    }

    public var openAICompatibleModelLabel: String {
        if availability.openAICompatibleConfigured && !availability.openAICompatibleModel.isEmpty {
            return "本地 / OpenAI 兼容网关（\(availability.openAICompatibleModel)）"
        }
        return LLMProviderSelection.openAICompatible.displayName
    }

    public var activeRealtimeDeployment: String {
        let refinementSelection: TextModelSelection
        switch selectedProvider {
        case .appleIntelligence:
            refinementSelection = .appleIntelligence
        case .azureFoundry:
            refinementSelection = .azureFoundry
        case .openAICompatible:
            refinementSelection = .openAICompatible
        }
        return StageModelSettings(
            speech: speechModel, localASR: localASR, convergence: convergenceStrategy,
            intent: intentModel, tone: toneModel,
            refinement: refinementSelection,
            refinementEnabled: refinementEnabled,
            skipAnalysis: skipContentAnalysis,
            realtimeDeployment: savedRealtimeDeployment,
            realtimeStreamModel: hasExplicitStreamModel ? realtimeStreamModel : nil,
            gptRealtimeDeployment: savedGPTRealtimeDeployment,
            maiRealtimeDeployment: savedMAIRealtimeDeployment
        ).resolvedRealtimeDeployment(
            gptDefault: availability.gptRealtimeDeployment,
            maiDefault: availability.maiRealtimeDeployment,
            legacyDefault: availability.realtimeDeployment
        )
    }

    public var realtimeReady: Bool {
        if realtimeStreamModel == .volcengineSeedASR {
            return availability.volcengineConfigured
        }
        return availability.batchConfigured && availability.realtimeCredentialsConfigured
            && !activeRealtimeDeployment.isEmpty
            && StageModelSettings.validDeploymentOverride(activeRealtimeDeployment)
    }

    public var volcengineConfigurationStatusText: String {
        guard availability.volcengineConfigured else {
            return VolcengineCredentialSource.none.displayName
        }
        let sourceText = availability.volcengineCredentialSource.displayName
        if !availability.volcengineMaskedAppID.isEmpty {
            return "\(sourceText) · AppID \(availability.volcengineMaskedAppID)"
        }
        return sourceText
    }

    public var canEditVolcengineKeychain: Bool {
        volcengineActions != nil
    }

    public var canEditOpenAICompatibleCredentials: Bool {
        openAICompatibleActions != nil
    }

    public var openAICompatibleBaseURLValidationError: String? {
        let trimmed = openAICompatibleBaseURLDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return OpenAICompatibleLLMCredentials.isValidBaseURL(trimmed)
            ? nil
            : "仅支持 https:// 或本机 http://127.0.0.1 / http://localhost / http://[::1] 地址"
    }

    public var openAICompatibleConfigurationStatusText: String {
        guard availability.openAICompatibleConfigured else {
            return OpenAICompatibleLLMCredentialSource.none.displayName
        }
        let transport = availability.openAICompatibleIsLoopback ? "本机 loopback" : "HTTPS"
        let sourceLabel: String
        switch availability.openAICompatibleCredentialSource {
        case .environment: sourceLabel = "来自环境变量"
        case .keychain: sourceLabel = "来自设置"
        case .privateFile: sourceLabel = "来自私密配置"
        case .none: sourceLabel = "已配置"
        }
        let keyLabel = availability.openAICompatibleHasAPIKey ? "含 Keychain Key" : "无 API Key"
        return "已配置 · \(transport) · \(sourceLabel)（\(keyLabel)）"
    }

    public var isSelectedMergeTextProviderAvailable: Bool {
        switch selectedProvider {
        case .azureFoundry:
            return availability.textConfigured
        case .appleIntelligence:
            return availability.appleIntelligenceAvailable
        case .openAICompatible:
            return availability.openAICompatibleConfigured
        }
    }

    public var isLLMMergeReady: Bool {
        convergenceStrategy == .llmMerge && isSelectedMergeTextProviderAvailable
    }

    public var speechStatus: String {
        if convergenceStrategy == .localOnly {
            return localASR == .whisperKit
                ? "仅用本地 WhisperKit 识别（不发起云端语音请求；首次录音时后台加载模型；大模型优化由下方开关独立控制）"
                : "仅用本地 Apple Speech 识别（不发起云端语音请求；大模型优化由下方开关独立控制）"
        }
        let localSuffix = localASR == .whisperKit
            ? " · WhisperKit 仅在「仅用本地」或云端未配置时生效，云端已配置时的实时预览与运行时失败兜底仍由 Apple Speech 承担"
            : ""
        let mergeSuffix: String
        if convergenceStrategy == .llmMerge {
            switch selectedProvider {
            case .azureFoundry:
                mergeSuffix = availability.textConfigured
                    ? " · 启用 LLM 双路合并"
                    : " · 文本模型未配置，双路合并将自动回退仅用云端"
            case .appleIntelligence:
                mergeSuffix = availability.appleIntelligenceAvailable
                    ? " · 启用 LLM 双路合并（Apple Intelligence）"
                    : " · Apple Intelligence 当前不可用，双路合并将自动回退仅用云端"
            case .openAICompatible:
                let label = availability.openAICompatibleIsLoopback ? "本地网关" : "OpenAI 兼容"
                mergeSuffix = availability.openAICompatibleConfigured
                    ? " · 启用 LLM 双路合并（\(label)）"
                    : " · 本地 / OpenAI 兼容网关未配置，双路合并将自动回退仅用云端"
            }
        } else {
            mergeSuffix = ""
        }
        switch speechModel {
        case .appleSpeech:
            return localASR == .whisperKit
                ? "使用本地 WhisperKit 离线识别"
                : "使用 Apple Speech 系统识别"
        case .batch:
            return availability.batchConfigured
                ? "松手后提交整段音频\(localSuffix)\(mergeSuffix)"
                : "云端未配置，当前回退本地 \(localASR == .whisperKit ? "WhisperKit" : "Apple Speech")"
        case .realtime:
            if realtimeReady {
                let model: String
                switch realtimeStreamModel {
                case .maiTranscribe2: model = "MAI-Transcribe-2"
                case .gptRealtime: model = "GPT 流式"
                case .volcengineSeedASR: model = "豆包 Seed-ASR"
                }
                return "实时配置就绪（\(model)）· 下次录音使用\(localSuffix)\(mergeSuffix)"
            }
            if realtimeStreamModel == .volcengineSeedASR {
                return availability.batchConfigured
                    ? "豆包 Seed-ASR 未配置凭据，当前回退整段转写\(localSuffix)\(mergeSuffix)"
                    : "豆包 Seed-ASR 未配置凭据，当前回退本地 \(localASR == .whisperKit ? "WhisperKit" : "Apple Speech")"
            }
            return availability.batchConfigured
                ? "实时配置未完成，当前回退整段转写\(localSuffix)\(mergeSuffix)"
                : "云端未配置，当前回退本地 \(localASR == .whisperKit ? "WhisperKit" : "Apple Speech")"
        }
    }

    public var hasSpeechWarning: Bool {
        if convergenceStrategy == .localOnly { return false }
        let speechUnavailable = speechModel == .realtime
            ? !realtimeReady
            : (speechModel == .batch && !availability.batchConfigured)
        let activeCloudAvailable = (speechModel == .realtime && realtimeReady)
            || (speechModel == .batch && availability.batchConfigured)
            || (speechModel == .realtime && availability.batchConfigured)
        let mergeUnavailable = convergenceStrategy == .llmMerge
            && speechModel != .appleSpeech
            && activeCloudAvailable
            && !isSelectedMergeTextProviderAvailable
        return speechUnavailable || mergeUnavailable
    }

    public var hasTextWarning: Bool {
        let needsText = refinementEnabled || convergenceStrategy == .llmMerge
        guard needsText else { return false }
        return !isSelectedMergeTextProviderAvailable
    }

    public var textWarningMessage: String {
        switch selectedProvider {
        case .azureFoundry:
            return "合并或精炼所选的云端模型尚未配置，请检查本机模型配置。"
        case .appleIntelligence:
            return "Apple Intelligence 当前不可用（设备不支持或未开启），双路合并将自动回退仅用云端，文本精炼需切换可用模型或开启 Apple Intelligence。"
        case .openAICompatible:
            return "本地 / OpenAI 兼容网关尚未配置有效的 Base URL 与 Model，请在下方填写并保存配置。"
        }
    }

    public func updateLocalASR(_ model: LocalASRSelection) async {
        localASR = model
        await preferences.setValue(model.rawValue, for: .localASRModel)
        notifyStages()
    }

    public func updateConvergenceStrategy(_ strategy: ConvergenceStrategy) async {
        convergenceStrategy = strategy
        await preferences.setValue(strategy.rawValue, for: .convergenceStrategy)
        notifyStages()
    }

    public func updateRefinementEnabled(_ enabled: Bool) async {
        refinementEnabled = enabled
        await preferences.setValue(enabled, for: .refinementEnabled)
        notifyStages()
    }

    public func updateSpeechModel(_ model: SpeechModelSelection) async {
        speechModel = model
        await preferences.setValue(model.rawValue, for: .speechModel)
        notifyStages()
    }

    public func updateIntentModel(_ model: TextModelSelection) async {
        intentModel = model
        await preferences.setValue(model.rawValue, for: .intentModel)
        notifyStages()
    }

    public func updateToneModel(_ model: TextModelSelection) async {
        toneModel = model
        await preferences.setValue(model.rawValue, for: .toneModel)
        notifyStages()
    }

    public func updateRealtimeStreamModel(_ kind: RealtimeStreamModelKind) async {
        realtimeStreamModel = kind
        hasExplicitStreamModel = true
        await preferences.setValue(kind.rawValue, for: .realtimeStreamModel)
        notifyStages()
    }

    public func saveVolcengineCredentials() async {
        guard !isMutatingVolcengineCredentials else { return }
        guard let volcengineActions else {
            volcengineStatusIsError = true
            volcengineStatusMessage = "当前视图未接入 Keychain 存储。"
            return
        }
        let credentials = VolcengineCredentials(
            appID: volcengineAppIDDraft,
            accessToken: volcengineAccessTokenDraft,
            resourceID: volcengineResourceIDDraft,
            endpoint: volcengineEndpointDraft
        )
        isMutatingVolcengineCredentials = true
        defer { isMutatingVolcengineCredentials = false }
        do {
            availability = try await volcengineActions.save(credentials)
            // 保存成功后立即清空内存中的 Access Token 草稿，避免明文长期滞留或回显。
            volcengineAccessTokenDraft = ""
            volcengineAppIDDraft = ""
            volcengineResourceIDDraft = availability.volcengineResourceID
            volcengineEndpointDraft = availability.volcengineEndpoint
            volcengineStatusIsError = false
            volcengineStatusMessage = availability.volcengineCredentialSource == .environment
                ? "已保存至设备本地 Keychain（当前由环境变量优先覆盖），下次录音生效。"
                : "已保存至设备本地 Keychain，下次录音立即生效。"
            notifyStages()
        } catch let error as VolcengineCredentialStoreError {
            volcengineStatusIsError = true
            volcengineStatusMessage = error.localizedDescription
        } catch {
            volcengineStatusIsError = true
            volcengineStatusMessage = VolcengineCredentialStoreError.storageFailure.localizedDescription
        }
    }

    public func clearVolcengineCredentials() async {
        guard !isMutatingVolcengineCredentials else { return }
        guard let volcengineActions else {
            volcengineStatusIsError = true
            volcengineStatusMessage = "当前视图未接入 Keychain 存储。"
            return
        }
        isMutatingVolcengineCredentials = true
        defer { isMutatingVolcengineCredentials = false }
        do {
            availability = try await volcengineActions.clear()
            volcengineAppIDDraft = ""
            volcengineAccessTokenDraft = ""
            volcengineResourceIDDraft = availability.volcengineResourceID
            volcengineEndpointDraft = availability.volcengineEndpoint
            volcengineStatusIsError = false
            volcengineStatusMessage = availability.volcengineConfigured
                ? "已清除 Keychain 凭据（当前仍使用\(availability.volcengineCredentialSource.displayName)）。"
                : "已清除设备本地 Keychain 中的豆包凭据。"
            notifyStages()
        } catch {
            volcengineStatusIsError = true
            volcengineStatusMessage = VolcengineCredentialStoreError.storageFailure.localizedDescription
        }
    }

    public func saveOpenAICompatibleCredentials() async {
        guard !isMutatingOpenAICompatibleCredentials else { return }
        guard let openAICompatibleActions else {
            openAICompatibleStatusIsError = true
            openAICompatibleStatusMessage = "当前视图未接入 OpenAI 兼容网关存储。"
            return
        }
        let credentials = OpenAICompatibleLLMCredentials(
            baseURL: openAICompatibleBaseURLDraft,
            model: openAICompatibleModelDraft,
            apiKey: openAICompatibleAPIKeyDraft
        )
        isMutatingOpenAICompatibleCredentials = true
        defer { isMutatingOpenAICompatibleCredentials = false }
        do {
            availability = try await openAICompatibleActions.save(credentials)
            // 保存成功后立即清空内存中的 API Key 草稿，避免明文长期滞留或回显。
            openAICompatibleAPIKeyDraft = ""
            openAICompatibleBaseURLDraft = availability.openAICompatibleBaseURL
            openAICompatibleModelDraft = availability.openAICompatibleModel
            openAICompatibleStatusIsError = false
            openAICompatibleStatusMessage = availability.openAICompatibleCredentialSource == .environment
                ? "已保存至设备本地 Keychain（当前由环境变量优先覆盖），下次精炼生效。"
                : "已保存配置，下次精炼立即生效。"
            notifyStages()
        } catch let error as OpenAICompatibleLLMCredentialStoreError {
            openAICompatibleStatusIsError = true
            openAICompatibleStatusMessage = error.localizedDescription
        } catch {
            openAICompatibleStatusIsError = true
            openAICompatibleStatusMessage = OpenAICompatibleLLMCredentialStoreError.storageFailure.localizedDescription
        }
    }

    public func clearOpenAICompatibleCredentials() async {
        guard !isMutatingOpenAICompatibleCredentials else { return }
        guard let openAICompatibleActions else {
            openAICompatibleStatusIsError = true
            openAICompatibleStatusMessage = "当前视图未接入 OpenAI 兼容网关存储。"
            return
        }
        isMutatingOpenAICompatibleCredentials = true
        defer { isMutatingOpenAICompatibleCredentials = false }
        do {
            availability = try await openAICompatibleActions.clear()
            openAICompatibleAPIKeyDraft = ""
            openAICompatibleBaseURLDraft = availability.openAICompatibleBaseURL
            openAICompatibleModelDraft = availability.openAICompatibleModel
            openAICompatibleStatusIsError = false
            openAICompatibleStatusMessage = availability.openAICompatibleConfigured
                ? "已清除设置页配置（当前仍使用\(availability.openAICompatibleCredentialSource.displayName)）。"
                : "已清除本地 / OpenAI 兼容网关配置。"
            notifyStages()
        } catch {
            openAICompatibleStatusIsError = true
            openAICompatibleStatusMessage = OpenAICompatibleLLMCredentialStoreError.storageFailure.localizedDescription
        }
    }

    public func saveStreamDeployments() async {
        let legacy = realtimeDeploymentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let gpt = gptRealtimeDeploymentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let mai = maiRealtimeDeploymentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard [legacy, gpt, mai].allSatisfy(StageModelSettings.validDeploymentOverride) else {
            deploymentMessage = "部署名只能包含字母、数字、点、横线和下划线，最多 128 个字符。"
            return
        }
        if legacy != savedRealtimeDeployment || !legacy.isEmpty {
            await preferences.setValue(legacy, for: .realtimeDeployment)
        }
        await preferences.setValue(gpt, for: .gptRealtimeDeployment)
        await preferences.setValue(mai, for: .maiRealtimeDeployment)
        savedRealtimeDeployment = legacy
        savedGPTRealtimeDeployment = gpt
        savedMAIRealtimeDeployment = mai
        realtimeDeploymentDraft = legacy
        gptRealtimeDeploymentDraft = gpt
        maiRealtimeDeploymentDraft = mai
        deploymentMessage = "已保存，下次录音生效。"
        notifyStages()
    }

    public func saveRealtimeDeployment() async {
        let value = realtimeDeploymentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard StageModelSettings.validDeploymentOverride(value) else {
            deploymentMessage = "部署名只能包含字母、数字、点、横线和下划线，最多 128 个字符。"
            return
        }
        await preferences.setValue(value, for: .realtimeDeployment)
        savedRealtimeDeployment = value
        realtimeDeploymentDraft = value
        deploymentMessage = "已保存，下次录音生效。"
        notifyStages()
    }

    private func notifyStages() {
        NotificationCenter.default.post(name: PreferencesNotification.stageModelsDidChange, object: nil)
    }

    public func updateProvider(_ provider: LLMProviderSelection) async {
        selectedProvider = provider
        await preferences.setValue(provider.rawValue, for: .llmProvider)
        NotificationCenter.default.post(name: PreferencesNotification.llmProviderDidChange, object: nil)
    }

    public func updateSkipContentAnalysis(_ skip: Bool) async {
        _ = skip
        skipContentAnalysis = true
        await preferences.setValue(true, for: .llmSkipContentAnalysis)
        NotificationCenter.default.post(name: PreferencesNotification.llmAnalysisSettingsDidChange, object: nil)
    }
}
