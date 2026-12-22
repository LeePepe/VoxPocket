import Foundation

public enum SpeechModelSelection: String, Codable, CaseIterable, Sendable {
    case realtime, batch, appleSpeech
}

public enum LocalASRSelection: String, Codable, CaseIterable, Sendable {
    case appleSpeech
    case whisperKit

    public var displayName: String {
        switch self {
        case .appleSpeech: return "Apple Speech（系统实时）"
        case .whisperKit: return "WhisperKit（本地大模型）"
        }
    }
}

public enum ConvergenceStrategy: String, Codable, CaseIterable, Sendable {
    case cloudOnly
    case localOnly
    case llmMerge

    public var displayName: String {
        switch self {
        case .cloudOnly: return "仅用云端（失败兜底本地）"
        case .localOnly: return "仅用本地识别（ASR 离线，润色独立控制）"
        case .llmMerge: return "LLM 双路合并（本地 + 云端）"
        }
    }
}

public enum TextModelSelection: String, Codable, CaseIterable, Sendable {
    case appleIntelligence, azureFoundry, openAICompatible

    public var displayName: String {
        switch self {
        case .appleIntelligence: return "Apple Intelligence"
        case .azureFoundry: return "Azure Foundry"
        case .openAICompatible: return "本地 / OpenAI 兼容网关"
        }
    }
}

public enum RealtimeStreamModelKind: String, Codable, CaseIterable, Sendable {
    case gptRealtime
    case maiTranscribe2
    case volcengineSeedASR

    public var displayName: String {
        switch self {
        case .gptRealtime: return "GPT 流式转写 (gpt-live-transcribe)"
        case .maiTranscribe2: return "MAI-Transcribe-2 流式转写"
        case .volcengineSeedASR: return "豆包 Seed-ASR"
        }
    }
}

/// 只包含非敏感选择；模型端点和凭据仍由运行时私密配置提供。
public struct StageModelSettings: Equatable, Sendable {
    public var speech: SpeechModelSelection
    public var localASR: LocalASRSelection
    public var convergence: ConvergenceStrategy
    public var intent: TextModelSelection
    public var tone: TextModelSelection
    public var refinement: TextModelSelection
    public var refinementEnabled: Bool
    public var skipAnalysis: Bool
    public var realtimeDeployment: String
    public var realtimeStreamModel: RealtimeStreamModelKind
    public var hasExplicitRealtimeStreamModel: Bool
    public var gptRealtimeDeployment: String
    public var maiRealtimeDeployment: String
    public var autoDetectLanguage: Bool

    public init(speech: SpeechModelSelection = .realtime,
                localASR: LocalASRSelection = .appleSpeech,
                convergence: ConvergenceStrategy = .cloudOnly,
                intent: TextModelSelection = .appleIntelligence,
                tone: TextModelSelection = .appleIntelligence,
                refinement: TextModelSelection = .azureFoundry,
                refinementEnabled: Bool = true,
                skipAnalysis: Bool = true, realtimeDeployment: String = "",
                realtimeStreamModel: RealtimeStreamModelKind? = nil,
                hasExplicitRealtimeStreamModel: Bool = false,
                gptRealtimeDeployment: String = "", maiRealtimeDeployment: String = "",
                autoDetectLanguage: Bool = true) {
        self.speech = speech
        self.localASR = localASR
        self.convergence = convergence
        self.intent = intent; self.tone = tone
        self.refinement = refinement
        self.refinementEnabled = refinementEnabled
        self.skipAnalysis = skipAnalysis
        self.realtimeDeployment = Self.sanitizedDeployment(realtimeDeployment)
        self.gptRealtimeDeployment = Self.sanitizedDeployment(gptRealtimeDeployment)
        self.maiRealtimeDeployment = Self.sanitizedDeployment(maiRealtimeDeployment)
        self.hasExplicitRealtimeStreamModel = hasExplicitRealtimeStreamModel || realtimeStreamModel != nil
        self.realtimeStreamModel = realtimeStreamModel
            ?? (!self.gptRealtimeDeployment.isEmpty && self.maiRealtimeDeployment.isEmpty ? .gptRealtime : .maiTranscribe2)
        self.autoDetectLanguage = autoDetectLanguage
    }

    public static func load(from store: any PreferencesStore) async -> Self {
        let speech: String? = await store.getValue(for: .speechModel)
        let localASR: String? = await store.getValue(for: .localASRModel)
        let convergence: String? = await store.getValue(for: .convergenceStrategy)
        let intent: String? = await store.getValue(for: .intentModel)
        let tone: String? = await store.getValue(for: .toneModel)
        let refinement: String? = await store.getValue(for: .llmProvider)
        let refinementEnabled: Bool? = await store.getValue(for: .refinementEnabled)
        let deployment: String? = await store.getValue(for: .realtimeDeployment)
        let gptDeployment: String? = await store.getValue(for: .gptRealtimeDeployment)
        let maiDeployment: String? = await store.getValue(for: .maiRealtimeDeployment)
        let storedStreamModel: String? = await store.getValue(for: .realtimeStreamModel)
        let autoDetect: Bool = await store.getValue(for: .speechAutoDetectLanguageEnabled) ?? true
        let gpt = sanitizedDeployment(gptDeployment ?? "")
        let mai = sanitizedDeployment(maiDeployment ?? "")
        let streamModel = storedStreamModel.flatMap(RealtimeStreamModelKind.init(rawValue:))
        return Self(speech: speech.flatMap(SpeechModelSelection.init(rawValue:)) ?? .realtime,
                    localASR: localASR.flatMap(LocalASRSelection.init(rawValue:)) ?? .appleSpeech,
                    convergence: convergence.flatMap(ConvergenceStrategy.init(rawValue:)) ?? .cloudOnly,
                    intent: intent.flatMap(TextModelSelection.init(rawValue:)) ?? .appleIntelligence,
                    tone: tone.flatMap(TextModelSelection.init(rawValue:)) ?? .appleIntelligence,
                    refinement: refinement.flatMap(TextModelSelection.init(rawValue:)) ?? .azureFoundry,
                    refinementEnabled: refinementEnabled ?? true,
                    skipAnalysis: true,
                    realtimeDeployment: sanitizedDeployment(deployment ?? ""),
                    realtimeStreamModel: streamModel,
                    gptRealtimeDeployment: gpt,
                    maiRealtimeDeployment: mai,
                    autoDetectLanguage: autoDetect)
    }

    public func effectiveRealtimeStreamModel(
        gptDefault: String = "",
        maiDefault: String = "",
        volcengineConfigured: Bool = false
    ) -> RealtimeStreamModelKind {
        if hasExplicitRealtimeStreamModel { return realtimeStreamModel }
        let gpt = !gptRealtimeDeployment.isEmpty ? gptRealtimeDeployment : Self.sanitizedDeployment(gptDefault)
        let mai = !maiRealtimeDeployment.isEmpty ? maiRealtimeDeployment : Self.sanitizedDeployment(maiDefault)
        if !mai.isEmpty { return .maiTranscribe2 }
        if !gpt.isEmpty { return .gptRealtime }
        if volcengineConfigured { return .volcengineSeedASR }
        return .maiTranscribe2
    }

    public func resolvedRealtimeDeployment(gptDefault: String = "", maiDefault: String = "",
                                           legacyDefault: String = "") -> String {
        let candidates: [String]
        switch effectiveRealtimeStreamModel(gptDefault: gptDefault, maiDefault: maiDefault) {
        case .maiTranscribe2:
            candidates = [maiRealtimeDeployment, maiDefault, realtimeDeployment, legacyDefault]
        case .gptRealtime:
            candidates = [gptRealtimeDeployment, gptDefault, realtimeDeployment, legacyDefault]
        case .volcengineSeedASR:
            return ""
        }
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, Self.validDeploymentOverride(trimmed) { return trimmed }
        }
        return ""
    }

    public static func validDeploymentOverride(_ value: String) -> Bool {
        value.isEmpty || (value.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil
                         && !value.contains("\n") && !value.contains("\r"))
    }

    /// 仅基于非敏感枚举选择生成菜单栏等轻量展示所需的提供商简称（绝不接触 URL、端口或凭据）。
    public var preferredDisplayLabels: (asr: String, llm: String) {
        let asrLabel: String
        if convergence == .localOnly || speech == .appleSpeech {
            asrLabel = localASR == .whisperKit ? "WhisperKit" : "Apple Speech"
        } else if speech == .batch {
            asrLabel = "Azure Batch"
        } else if hasExplicitRealtimeStreamModel {
            switch realtimeStreamModel {
            case .volcengineSeedASR:
                asrLabel = "豆包 Seed-ASR"
            case .gptRealtime, .maiTranscribe2:
                asrLabel = "Azure Realtime"
            }
        } else {
            asrLabel = "实时语音识别"
        }

        let llmLabel: String
        switch refinement {
        case .appleIntelligence:
            llmLabel = "Apple Intelligence"
        case .openAICompatible:
            llmLabel = "本地网关"
        case .azureFoundry:
            llmLabel = "Azure Foundry"
        }

        return (asr: asrLabel, llm: llmLabel)
    }

    /// 同步从 `UserDefaults` 读取 `StageModelSettings`（供菜单栏启动前零服务副作用初始化使用）。
    public static func loadSynchronously(from defaults: UserDefaults = .standard) -> Self {
        let decoder = JSONDecoder()
        func decodeString(_ key: PreferencesKey) -> String? {
            guard let data = defaults.data(forKey: key.rawValue) else { return nil }
            return try? decoder.decode(String.self, from: data)
        }
        func decodeBool(_ key: PreferencesKey) -> Bool? {
            guard let data = defaults.data(forKey: key.rawValue) else { return nil }
            return try? decoder.decode(Bool.self, from: data)
        }
        let gpt = sanitizedDeployment(decodeString(.gptRealtimeDeployment) ?? "")
        let mai = sanitizedDeployment(decodeString(.maiRealtimeDeployment) ?? "")
        let streamModel = decodeString(.realtimeStreamModel).flatMap(RealtimeStreamModelKind.init(rawValue:))
        return Self(
            speech: decodeString(.speechModel).flatMap(SpeechModelSelection.init(rawValue:)) ?? .realtime,
            localASR: decodeString(.localASRModel).flatMap(LocalASRSelection.init(rawValue:)) ?? .appleSpeech,
            convergence: decodeString(.convergenceStrategy).flatMap(ConvergenceStrategy.init(rawValue:)) ?? .cloudOnly,
            intent: decodeString(.intentModel).flatMap(TextModelSelection.init(rawValue:)) ?? .appleIntelligence,
            tone: decodeString(.toneModel).flatMap(TextModelSelection.init(rawValue:)) ?? .appleIntelligence,
            refinement: decodeString(.llmProvider).flatMap(TextModelSelection.init(rawValue:)) ?? .azureFoundry,
            refinementEnabled: decodeBool(.refinementEnabled) ?? true,
            skipAnalysis: true,
            realtimeDeployment: sanitizedDeployment(decodeString(.realtimeDeployment) ?? ""),
            realtimeStreamModel: streamModel,
            gptRealtimeDeployment: gpt,
            maiRealtimeDeployment: mai,
            autoDetectLanguage: decodeBool(.speechAutoDetectLanguageEnabled) ?? true
        )
    }

    private static func sanitizedDeployment(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return validDeploymentOverride(trimmed) ? trimmed : ""
    }
}

/// 设置页只接收非敏感的能力与展示信息，不接触运行时凭据。
public struct ModelSettingsAvailability: Equatable, Sendable {
    public let batchConfigured: Bool
    public let realtimeCredentialsConfigured: Bool
    public let realtimeDeployment: String
    public let gptRealtimeDeployment: String
    public let maiRealtimeDeployment: String
    public let textConfigured: Bool
    public let textModelName: String
    public let appleIntelligenceAvailable: Bool
    public let volcengineConfigured: Bool
    public let volcengineCredentialSource: VolcengineCredentialSource
    public let volcengineMaskedAppID: String
    public let volcengineResourceID: String
    public let volcengineEndpoint: String
    public let openAICompatibleConfigured: Bool
    public let openAICompatibleIsLoopback: Bool
    public let openAICompatibleCredentialSource: OpenAICompatibleLLMCredentialSource
    public let openAICompatibleBaseURL: String
    public let openAICompatibleModel: String
    public let openAICompatibleHasAPIKey: Bool

    public init(batchConfigured: Bool = false, realtimeCredentialsConfigured: Bool = false,
                realtimeDeployment: String = "", textConfigured: Bool = false, textModelName: String = "",
                gptRealtimeDeployment: String = "", maiRealtimeDeployment: String = "",
                appleIntelligenceAvailable: Bool = false,
                volcengineConfigured: Bool = false,
                volcengineCredentialSource: VolcengineCredentialSource = .none,
                volcengineMaskedAppID: String = "",
                volcengineResourceID: String = "",
                volcengineEndpoint: String = "",
                openAICompatibleConfigured: Bool = false,
                openAICompatibleIsLoopback: Bool = false,
                openAICompatibleCredentialSource: OpenAICompatibleLLMCredentialSource = .none,
                openAICompatibleBaseURL: String = "",
                openAICompatibleModel: String = "",
                openAICompatibleHasAPIKey: Bool = false) {
        self.batchConfigured = batchConfigured
        self.realtimeCredentialsConfigured = realtimeCredentialsConfigured
        self.realtimeDeployment = realtimeDeployment
        self.gptRealtimeDeployment = gptRealtimeDeployment
        self.maiRealtimeDeployment = maiRealtimeDeployment
        self.textConfigured = textConfigured
        self.textModelName = textModelName
        self.appleIntelligenceAvailable = appleIntelligenceAvailable
        self.volcengineConfigured = volcengineConfigured
        self.volcengineCredentialSource = volcengineCredentialSource
        self.volcengineMaskedAppID = volcengineMaskedAppID
        self.volcengineResourceID = volcengineResourceID
        self.volcengineEndpoint = volcengineEndpoint
        self.openAICompatibleConfigured = openAICompatibleConfigured
        self.openAICompatibleIsLoopback = openAICompatibleIsLoopback
        self.openAICompatibleCredentialSource = openAICompatibleCredentialSource
        self.openAICompatibleBaseURL = openAICompatibleBaseURL
        self.openAICompatibleModel = openAICompatibleModel
        self.openAICompatibleHasAPIKey = openAICompatibleHasAPIKey
    }
}
