import VoxCore
import VoxRefine
import Foundation
import VoxLLM
import VoxSpeech
import VoxWorkflow
import VoxKitBridge
import Preferences
import OSLog

/// App 内 LLM 固定配置（非敏感项）
@MainActor
enum LLMAppConfig {
    private(set) static var runtimeEnvironment = ProcessInfo.processInfo.environment
    /// 进程自身环境变量（不含 `config.private.json` 回填），用于严格区分 env > Keychain > private file 优先级。
    private(set) static var processEnvironment = ProcessInfo.processInfo.environment
    /// 来自 `config.private.json` 的默认值快照。
    private(set) static var privateFileEnvironment: [String: String] = [:]
    private(set) static var initialStageModelSettings = StageModelSettings()
    static var volcengineCredentialStore: any VolcengineCredentialStore = KeychainVolcengineCredentialStore()
    static var openAICompatibleCredentialStore: any OpenAICompatibleLLMCredentialStore = KeychainOpenAICompatibleLLMCredentialStore()
    private static let configurationTask = Task {
        try await DefaultPrivateModelConfigurationLoader().load(environment: ProcessInfo.processInfo.environment)
    }

    /// SwiftUI 及各入口创建服务之前等待同一次后台加载；不修改进程全局环境。
    static func loadRuntimeConfiguration() async throws {
        let configuration = try await configurationTask.value
        _ = await volcengineCredentialStore.loadAsync()
        _ = await openAICompatibleCredentialStore.loadAsync()
        processEnvironment = ProcessInfo.processInfo.environment
        privateFileEnvironment = configuration.privateFileEnvironmentValues
        runtimeEnvironment = configuration.environmentValues
        initialStageModelSettings = await StageModelSettings.load(from: UserDefaultsPreferencesStore.shared)
        let source = configuration.loadedPrivateFile ? "private_file" : "environment"
        let speechReady = transcriptionConfig(environment: runtimeEnvironment) != nil
        let volcengineReady = volcengineRealtimeTranscriptionConfig(environment: runtimeEnvironment) != nil
        let textReady = refinementAPIKey(environment: runtimeEnvironment) != nil && azureEndpoint != nil
        let openAICompatibleReady = openAICompatibleLLMConfig(environment: runtimeEnvironment) != nil
        Logger(subsystem: "com.leepepe.voxpocket", category: "ModelConfiguration")
            .info("source=\(source, privacy: .public) transcription_ready=\(speechReady) volcengine_ready=\(volcengineReady) refinement_ready=\(textReady) openai_compatible_ready=\(openAICompatibleReady)")
    }

    // MARK: - Volcengine Seed-ASR 凭据优先级（env > Keychain > config.private.json）

    struct ResolvedVolcengineCredentials: Equatable, Sendable {
        let credentials: VolcengineCredentials?
        let source: VolcengineCredentialSource
    }

    /// 解析豆包 / 火山引擎凭据：
    /// 1. 进程环境变量（`VOLCENGINE_APP_ID` / `VOLCENGINE_ACCESS_TOKEN`，可选 `VOLCENGINE_RESOURCE_ID` / `VOLCENGINE_SAUC_ENDPOINT`）
    /// 2. 设备本地 Apple Keychain（设置页保存，实时生效无需重启）
    /// 3. 沙箱 `config.private.json`（`volcengine` 段）
    ///
    /// 当传入自定义 `environment`（例如单测或显式注入）且未单独传入 `privateFileEnvironment` 时，
    /// 直接以 `environment` 视作环境变量源。
    static func resolvedVolcengineCredentials(
        environment: [String: String]? = nil,
        privateFileEnvironment explicitPrivateFileEnv: [String: String]? = nil,
        credentialStore: (any VolcengineCredentialStore)? = nil
    ) -> ResolvedVolcengineCredentials {
        let store = credentialStore ?? volcengineCredentialStore
        let envSource: [String: String]
        let fileSource: [String: String]
        if let environment {
            if let explicitPrivateFileEnv {
                envSource = environment
                fileSource = explicitPrivateFileEnv
            } else if environment == runtimeEnvironment, !privateFileEnvironment.isEmpty {
                envSource = processEnvironment
                fileSource = privateFileEnvironment
            } else {
                envSource = environment
                fileSource = [:]
            }
        } else {
            envSource = processEnvironment
            fileSource = privateFileEnvironment
        }

        if let envCreds = credentials(from: envSource) {
            return ResolvedVolcengineCredentials(credentials: envCreds, source: .environment)
        }
        if let stored = store.load(),
           VolcengineCredentials.isValidCredentialValue(stored.appID),
           VolcengineCredentials.isValidCredentialValue(stored.accessToken),
           VolcengineCredentials.isValidResourceID(stored.resourceID),
           VolcengineCredentials.isValidEndpoint(stored.endpoint) {
            return ResolvedVolcengineCredentials(credentials: stored, source: .keychain)
        }
        if let fileCreds = credentials(from: fileSource) {
            return ResolvedVolcengineCredentials(credentials: fileCreds, source: .privateFile)
        }
        return ResolvedVolcengineCredentials(credentials: nil, source: .none)
    }

    static func volcengineRealtimeTranscriptionConfig(
        environment: [String: String]? = nil,
        privateFileEnvironment: [String: String]? = nil,
        credentialStore: (any VolcengineCredentialStore)? = nil,
        autoDetectLanguage: Bool = true,
        boostingTableName: String? = nil
    ) -> VolcengineRealtimeTranscriptionConfig? {
        let resolved = resolvedVolcengineCredentials(
            environment: environment,
            privateFileEnvironment: privateFileEnvironment,
            credentialStore: credentialStore
        )
        guard let creds = resolved.credentials,
              let endpointURL = URL(string: creds.effectiveEndpoint) else {
            return nil
        }
        let tableFromEnv = nonempty((environment ?? runtimeEnvironment)["VOLCENGINE_BOOSTING_TABLE_NAME"])
        let effectiveTable = nonempty(boostingTableName) ?? tableFromEnv
        return try? VolcengineRealtimeTranscriptionConfig(
            endpoint: endpointURL,
            appID: Credential(rawValue: creds.appID),
            accessToken: Credential(rawValue: creds.accessToken),
            resourceID: creds.effectiveResourceID,
            boostingTableName: effectiveTable,
            autoDetectLanguage: autoDetectLanguage
        )
    }

    /// 将用户录入的豆包凭据在后台异步保存至设备本地 Keychain 并广播通知，下次录音立即生效。
    static func saveVolcengineCredentials(
        _ credentials: VolcengineCredentials,
        credentialStore: (any VolcengineCredentialStore)? = nil,
        notificationCenter: NotificationCenter = .default
    ) async throws {
        let store = credentialStore ?? volcengineCredentialStore
        try await store.saveAsync(credentials)
        notificationCenter.post(name: PreferencesNotification.volcengineCredentialsDidChange, object: nil)
    }

    /// 在后台异步清除设备本地 Keychain 中的豆包凭据并广播通知。
    static func clearVolcengineCredentials(
        credentialStore: (any VolcengineCredentialStore)? = nil,
        notificationCenter: NotificationCenter = .default
    ) async throws {
        let store = credentialStore ?? volcengineCredentialStore
        try await store.clearAsync()
        notificationCenter.post(name: PreferencesNotification.volcengineCredentialsDidChange, object: nil)
    }

    /// 在后台刷新设备本地 Keychain 缓存快照（避免在主线程触发 `SecItemCopyMatching`）。
    static func refreshVolcengineCredentialsCache(
        credentialStore: (any VolcengineCredentialStore)? = nil
    ) async {
        let store = credentialStore ?? volcengineCredentialStore
        _ = await store.loadAsync()
    }

    private static func credentials(from source: [String: String]) -> VolcengineCredentials? {
        guard let appID = nonempty(source["VOLCENGINE_APP_ID"]),
              let accessToken = nonempty(source["VOLCENGINE_ACCESS_TOKEN"]),
              VolcengineCredentials.isValidCredentialValue(appID),
              VolcengineCredentials.isValidCredentialValue(accessToken) else {
            return nil
        }
        let resourceID = nonempty(source["VOLCENGINE_RESOURCE_ID"]) ?? ""
        let endpoint = nonempty(source["VOLCENGINE_SAUC_ENDPOINT"]) ?? ""
        guard VolcengineCredentials.isValidResourceID(resourceID),
              VolcengineCredentials.isValidEndpoint(endpoint) else {
            return nil
        }
        return VolcengineCredentials(
            appID: appID,
            accessToken: accessToken,
            resourceID: resourceID,
            endpoint: endpoint
        )
    }

    // MARK: - OpenAI-Compatible LLM 网关凭据优先级（env > Keychain > config.private.json）

    struct ResolvedOpenAICompatibleCredentials: Equatable, Sendable {
        let credentials: OpenAICompatibleLLMCredentials?
        let source: OpenAICompatibleLLMCredentialSource
    }

    /// 解析本地 / 自定义 OpenAI-compatible HTTP 网关配置：
    /// 1. 进程环境变量（`VOX_OPENAI_COMPATIBLE_BASE_URL`、`VOX_OPENAI_COMPATIBLE_MODEL`、可选 `VOX_OPENAI_COMPATIBLE_API_KEY`）
    /// 2. 设备本地 Apple Keychain（设置页保存，实时生效无需重启）
    /// 3. 沙箱 `config.private.json`（`openAICompatible` 段）
    static func resolvedOpenAICompatibleCredentials(
        environment: [String: String]? = nil,
        privateFileEnvironment explicitPrivateFileEnv: [String: String]? = nil,
        credentialStore: (any OpenAICompatibleLLMCredentialStore)? = nil
    ) -> ResolvedOpenAICompatibleCredentials {
        let store = credentialStore ?? openAICompatibleCredentialStore
        let envSource: [String: String]
        let fileSource: [String: String]
        if let environment {
            if let explicitPrivateFileEnv {
                envSource = environment
                fileSource = explicitPrivateFileEnv
            } else if environment == runtimeEnvironment, !privateFileEnvironment.isEmpty {
                envSource = processEnvironment
                fileSource = privateFileEnvironment
            } else {
                envSource = environment
                fileSource = [:]
            }
        } else {
            envSource = processEnvironment
            fileSource = privateFileEnvironment
        }

        if let envCreds = openAICompatibleCredentials(from: envSource) {
            return ResolvedOpenAICompatibleCredentials(credentials: envCreds, source: .environment)
        }
        if let stored = store.load(), stored.isComplete {
            return ResolvedOpenAICompatibleCredentials(credentials: stored, source: .keychain)
        }
        if let fileCreds = openAICompatibleCredentials(from: fileSource) {
            return ResolvedOpenAICompatibleCredentials(credentials: fileCreds, source: .privateFile)
        }
        return ResolvedOpenAICompatibleCredentials(credentials: nil, source: .none)
    }

    static func openAICompatibleLLMConfig(
        environment: [String: String]? = nil,
        privateFileEnvironment: [String: String]? = nil,
        credentialStore: (any OpenAICompatibleLLMCredentialStore)? = nil
    ) -> OpenAICompatibleLLMConfig? {
        let resolved = resolvedOpenAICompatibleCredentials(
            environment: environment,
            privateFileEnvironment: privateFileEnvironment,
            credentialStore: credentialStore
        )
        guard let creds = resolved.credentials,
              let baseURL = creds.parsedBaseURL else {
            return nil
        }
        let apiKey: Credential? = creds.hasAPIKey ? Credential(rawValue: creds.apiKey) : nil
        let config = OpenAICompatibleLLMConfig(
            baseURL: baseURL,
            model: creds.model,
            apiKey: apiKey
        )
        return config.isValid ? config : nil
    }

    /// 在后台异步保存本地 / OpenAI-compatible 网关配置（及可选 API Key）至设备本地 Keychain，并广播通知立即生效。
    static func saveOpenAICompatibleCredentials(
        _ credentials: OpenAICompatibleLLMCredentials,
        credentialStore: (any OpenAICompatibleLLMCredentialStore)? = nil,
        notificationCenter: NotificationCenter = .default
    ) async throws {
        let store = credentialStore ?? openAICompatibleCredentialStore
        try await store.saveAsync(credentials)
        notificationCenter.post(name: PreferencesNotification.openAICompatibleCredentialsDidChange, object: nil)
    }

    /// 在后台异步清除设备本地 Keychain 中的 OpenAI-compatible 网关配置并广播通知。
    static func clearOpenAICompatibleCredentials(
        credentialStore: (any OpenAICompatibleLLMCredentialStore)? = nil,
        notificationCenter: NotificationCenter = .default
    ) async throws {
        let store = credentialStore ?? openAICompatibleCredentialStore
        try await store.clearAsync()
        notificationCenter.post(name: PreferencesNotification.openAICompatibleCredentialsDidChange, object: nil)
    }

    /// 在后台刷新设备本地 Keychain 缓存快照（避免在主线程触发 `SecItemCopyMatching`）。
    static func refreshOpenAICompatibleCredentialsCache(
        credentialStore: (any OpenAICompatibleLLMCredentialStore)? = nil
    ) async {
        let store = credentialStore ?? openAICompatibleCredentialStore
        _ = await store.loadAsync()
    }

    private static func openAICompatibleCredentials(from source: [String: String]) -> OpenAICompatibleLLMCredentials? {
        guard let rawBaseURL = nonempty(source["VOX_OPENAI_COMPATIBLE_BASE_URL"]),
              let rawModel = nonempty(source["VOX_OPENAI_COMPATIBLE_MODEL"]) else {
            return nil
        }
        let rawAPIKey = nonempty(source["VOX_OPENAI_COMPATIBLE_API_KEY"]) ?? ""
        let candidate = OpenAICompatibleLLMCredentials(
            baseURL: rawBaseURL,
            model: rawModel,
            apiKey: rawAPIKey
        )
        return candidate.isComplete ? candidate : nil
    }

    // MARK: - Transcriber

    /// 默认转录器提供者
    ///
    /// Apple 实时预览 + gpt-transcribe 终稿，地址与密钥由运行时配置提供。
    /// 云端配置不完整时回退 `.appleSpeech` 并输出配置告警。
    static let defaultPresetID = Preset.default.id
    /// 默认 provider（当用户未在设置中显式选择时）
    static let defaultProvider: LLMProviderType = .azureFoundry

    /// Azure Foundry 配置
    ///
    /// `azureEndpoint`：从环境变量 `AZURE_FOUNDRY_ENDPOINT` 读取；
    /// 未配置时尝试 `AZURE_OPENAI_ENDPOINT`，两者都缺失则 Azure 不可用。
    /// `azureModelIdentifier`：可通过 `AZURE_FOUNDRY_MODEL` 覆盖。
    static var azureEndpoint: URL? {
        azureEndpoint(environment: runtimeEnvironment)
    }
    static var azureModelIdentifier: String {
        azureModelIdentifier(environment: runtimeEnvironment)
    }
    static func azureEndpoint(environment: [String: String]) -> URL? {
        secureURL(environment["AZURE_FOUNDRY_ENDPOINT"] ?? environment["AZURE_OPENAI_ENDPOINT"])
    }
    static func azureModelIdentifier(environment: [String: String]) -> String {
        nonempty(environment["AZURE_FOUNDRY_MODEL"]) ?? "gpt-5.6-luna"
    }
    static let azureAPIVersion = "2024-05-01-preview"
    static let azureAuthMode: AzureFoundryAuthMode = .apiKey
    static let azureAPIStyle: AzureFoundryAPIStyle = .openAIV1

    static func transcriptionConfig(environment: [String: String]) -> AzureWhisperConfig? {
        guard let key = nonempty(environment["AZURE_API_KEY"]) ?? nonempty(environment["whisperkey"]) else { return nil }
        if let explicit = environment["AZURE_TRANSCRIPTION_ENDPOINT"] {
            guard let endpoint = secureURL(explicit) else { return nil }
            return AzureWhisperConfig(endpoint: endpoint, apiKey: Credential(rawValue: key))
        }
        guard var endpoint = secureURL(environment["AZURE_OPENAI_ENDPOINT"]),
              endpoint.path.isEmpty || endpoint.path == "/" else { return nil }
        let deployment = nonempty(environment["AZURE_TRANSCRIPTION_DEPLOYMENT"]) ?? "gpt-transcribe"
        guard deployment.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil else { return nil }
        endpoint.appendPathComponent("openai/deployments/\(deployment)/audio/transcriptions")
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "api-version", value: "2024-02-01")]
        guard let url = components?.url else { return nil }
        return AzureWhisperConfig(endpoint: url, apiKey: Credential(rawValue: key))
    }

    /// 独立实时部署显式启用（支持 GPT / MAI 双部署及旧部署名兼容）。
    static func realtimeTranscriptionConfig(
        environment: [String: String],
        deploymentOverride: String = "",
        streamModel: RealtimeStreamModelKind? = nil,
        gptDeploymentOverride: String = "",
        maiDeploymentOverride: String = "",
        autoDetectLanguage: Bool = true
    ) -> AzureRealtimeTranscriptionConfig? {
        let deployment: String?
        if let streamModel {
            switch streamModel {
            case .gptRealtime:
                deployment = nonempty(gptDeploymentOverride)
                    ?? nonempty(environment["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"])
                    ?? nonempty(deploymentOverride)
                    ?? nonempty(environment["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"])
            case .maiTranscribe2:
                deployment = nonempty(maiDeploymentOverride)
                    ?? nonempty(environment["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"])
                    ?? nonempty(deploymentOverride)
                    ?? nonempty(environment["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"])
            case .volcengineSeedASR:
                deployment = nil
            }
        } else if let explicit = nonempty(deploymentOverride) {
            deployment = explicit
        } else {
            deployment = nonempty(environment["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"])
                ?? nonempty(environment["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"])
                ?? nonempty(environment["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"])
        }
        guard let deployment,
              StageModelSettings.validDeploymentOverride(deployment),
              let endpoint = secureURL(environment["AZURE_OPENAI_ENDPOINT"]),
              let key = nonempty(environment["AZURE_API_KEY"]) ?? nonempty(environment["whisperkey"]) else { return nil }
        return (try? AzureRealtimeTranscriptionConfig(endpoint: endpoint, apiKey: Credential(rawValue: key), deployment: deployment))?
            .withAutoDetectLanguage(autoDetectLanguage)
    }

    static func realtimeTranscriptionConfig(
        environment: [String: String], settings: StageModelSettings
    ) -> AzureRealtimeTranscriptionConfig? {
        let deployment = settings.resolvedRealtimeDeployment(
            gptDefault: environment["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"] ?? "",
            maiDefault: environment["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"] ?? "",
            legacyDefault: environment["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"] ?? ""
        )
        guard !deployment.isEmpty else { return nil }
        return realtimeTranscriptionConfig(
            environment: environment,
            deploymentOverride: deployment,
            autoDetectLanguage: settings.autoDetectLanguage
        )
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    static func refinementAPIKey(environment: [String: String]) -> String? {
        ["AZURE_API_KEY", "kimikey", "VOX_AZURE_FOUNDRY_API_KEY"]
            .compactMap { nonempty(environment[$0]) }.first
    }

    private static func secureURL(_ raw: String?) -> URL? {
        guard let raw = nonempty(raw), let url = URL(string: raw), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil, url.fragment == nil else { return nil }
        return url
    }
    
    /// 保留既有本地意图/语气分析路由，精炼使用当前 provider。
    static let analysisProviderOverrides: [AnalysisStep: LLMProviderType] = [.intent: .appleIntelligence, .tone: .appleIntelligence]

    static func analysisOptions() -> [String: String] {
        var options: [String: String] = [:]
        for (step, provider) in analysisProviderOverrides {
            options["analysis.\(step.rawValue).provider"] = provider.rawValue
        }
        return options
    }
}
