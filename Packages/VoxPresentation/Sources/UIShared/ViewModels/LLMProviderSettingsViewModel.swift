import Foundation
import Preferences

public enum LLMProviderSelection: String, CaseIterable, Codable, Sendable {
    case appleIntelligence
    case azureFoundry

    public var displayName: String {
        switch self {
        case .appleIntelligence:
            return "Apple Intelligence"
        case .azureFoundry:
            return "Azure Foundry"
        }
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
    public let availability: ModelSettingsAvailability
    private var savedRealtimeDeployment = ""
    private var savedGPTRealtimeDeployment = ""
    private var savedMAIRealtimeDeployment = ""
    private var hasExplicitStreamModel = false

    private let preferences: UserDefaultsPreferencesStore

    public init(preferences: UserDefaultsPreferencesStore = .shared,
                availability: ModelSettingsAvailability = .init()) {
        self.preferences = preferences
        self.availability = availability
    }

    public func load() async {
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
        realtimeStreamModel = stages.effectiveRealtimeStreamModel(
            gptDefault: availability.gptRealtimeDeployment,
            maiDefault: availability.maiRealtimeDeployment
        )
    }

    public var cloudModelLabel: String {
        availability.textModelName.isEmpty ? "Azure · 未配置模型" : "\(availability.textModelName) · Azure"
    }

    public var activeRealtimeDeployment: String {
        StageModelSettings(
            speech: speechModel, localASR: localASR, convergence: convergenceStrategy,
            intent: intentModel, tone: toneModel,
            refinement: selectedProvider == .appleIntelligence ? .appleIntelligence : .azureFoundry,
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
        availability.batchConfigured && availability.realtimeCredentialsConfigured
            && !activeRealtimeDeployment.isEmpty
            && StageModelSettings.validDeploymentOverride(activeRealtimeDeployment)
    }

    public var isSelectedMergeTextProviderAvailable: Bool {
        switch selectedProvider {
        case .azureFoundry:
            return availability.textConfigured
        case .appleIntelligence:
            return availability.appleIntelligenceAvailable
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
                let model = realtimeStreamModel == .maiTranscribe2 ? "MAI-Transcribe-2" : "GPT 流式"
                return "实时配置就绪（\(model)）· 下次录音使用\(localSuffix)\(mergeSuffix)"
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
        let mergeUnavailable = convergenceStrategy == .llmMerge
            && speechModel != .appleSpeech
            && availability.batchConfigured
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
