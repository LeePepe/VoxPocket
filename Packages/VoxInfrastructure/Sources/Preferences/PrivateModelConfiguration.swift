import Foundation

public enum PrivateModelConfigurationError: String, Error, Sendable, LocalizedError {
    case unreadable, unsafeFile, oversized, invalidJSON, invalidFields

    public var errorDescription: String? {
        switch self {
        case .unreadable: "无法读取本机模型配置。请检查沙箱配置路径。"
        case .unsafeFile: "本机模型配置必须为当前用户所有的普通文件，权限为 0600。"
        case .oversized: "本机模型配置不能超过 64 KiB。"
        case .invalidJSON: "本机模型配置不是有效 JSON；请参考 config.example.json。"
        case .invalidFields: "请检查本机模型配置中的 HTTPS 根地址、密钥和部署名。"
        }
    }
}

/// 仅映射允许的已配置模型字段（Azure / Volcengine / OpenAI-compatible）；不承载任意环境设置或文件路径。
struct PrivateModelConfiguration: Decodable, Sendable {
    struct Azure: Decodable, Sendable {
        let endpoint: String
        let apiKey: String
        let transcriptionDeployment: String
        let refinementDeployment: String
        let realtimeTranscriptionDeployment: String?
        let gptRealtimeTranscriptionDeployment: String?
        let maiRealtimeTranscriptionDeployment: String?
    }

    struct Volcengine: Decodable, Sendable {
        let appID: String
        let accessToken: String
        let resourceID: String?
        let endpoint: String?
    }

    struct OpenAICompatiblePrivateConfig: Decodable, Sendable {
        let baseURL: String
        let model: String
        let apiKey: String?
    }

    let azure: Azure?
    let volcengine: Volcengine?
    let openAICompatible: OpenAICompatiblePrivateConfig?

    static func decode(_ data: Data) throws -> PrivateModelConfiguration {
        do { return try JSONDecoder().decode(Self.self, from: data) }
        catch { throw PrivateModelConfigurationError.invalidJSON }
    }

    func environmentDefaults() throws -> [String: String] {
        guard azure != nil || volcengine != nil || openAICompatible != nil else {
            throw PrivateModelConfigurationError.invalidFields
        }
        var defaults: [String: String] = [:]
        if let azure {
            defaults.merge(try azureDefaults(azure)) { _, new in new }
        }
        if let volcengine {
            defaults.merge(try volcengineDefaults(volcengine)) { _, new in new }
        }
        if let openAICompatible {
            defaults.merge(try openAICompatibleDefaults(openAICompatible)) { _, new in new }
        }
        return defaults
    }

    private func azureDefaults(_ azure: Azure) throws -> [String: String] {
        let endpoint = azure.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = azure.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: endpoint), url.scheme == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              !key.isEmpty, !key.contains("\n"), !key.contains("\r"), key.count <= 8192,
              validDeployment(azure.transcriptionDeployment), validDeployment(azure.refinementDeployment) else {
            throw PrivateModelConfigurationError.invalidFields
        }
        // 文件默认值采用旧别名，使显式共享密钥或各工作负载的环境覆盖仍优先。
        var defaults = [
            "AZURE_OPENAI_ENDPOINT": url.absoluteString,
            "whisperkey": key,
            "kimikey": key,
            "AZURE_TRANSCRIPTION_DEPLOYMENT": azure.transcriptionDeployment,
            "AZURE_FOUNDRY_MODEL": azure.refinementDeployment
        ]
        if let realtime = azure.realtimeTranscriptionDeployment {
            guard validDeployment(realtime) else { throw PrivateModelConfigurationError.invalidFields }
            defaults["AZURE_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = realtime
        }
        if let gptRealtime = azure.gptRealtimeTranscriptionDeployment {
            guard validDeployment(gptRealtime) else { throw PrivateModelConfigurationError.invalidFields }
            defaults["AZURE_GPT_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = gptRealtime
        }
        if let maiRealtime = azure.maiRealtimeTranscriptionDeployment {
            guard validDeployment(maiRealtime) else { throw PrivateModelConfigurationError.invalidFields }
            defaults["AZURE_MAI_REALTIME_TRANSCRIPTION_DEPLOYMENT"] = maiRealtime
        }
        return defaults
    }

    private func volcengineDefaults(_ volcengine: Volcengine) throws -> [String: String] {
        let appID = volcengine.appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let accessToken = volcengine.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard VolcengineCredentials.isValidCredentialValue(appID),
              VolcengineCredentials.isValidCredentialValue(accessToken) else {
            throw PrivateModelConfigurationError.invalidFields
        }
        var defaults: [String: String] = [
            "VOLCENGINE_APP_ID": appID,
            "VOLCENGINE_ACCESS_TOKEN": accessToken
        ]
        if let rawResourceID = volcengine.resourceID {
            let trimmed = rawResourceID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, VolcengineCredentials.isValidResourceID(trimmed) else {
                throw PrivateModelConfigurationError.invalidFields
            }
            defaults["VOLCENGINE_RESOURCE_ID"] = trimmed
        }
        if let rawEndpoint = volcengine.endpoint {
            let trimmed = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, VolcengineCredentials.isValidEndpoint(trimmed) else {
                throw PrivateModelConfigurationError.invalidFields
            }
            defaults["VOLCENGINE_SAUC_ENDPOINT"] = trimmed
        }
        return defaults
    }

    private func openAICompatibleDefaults(_ config: OpenAICompatiblePrivateConfig) throws -> [String: String] {
        let baseURL = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let apiKey = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let validatedURL = OpenAICompatibleLLMCredentials.validatedBaseURL(baseURL),
              OpenAICompatibleLLMCredentials.isValidModelIdentifier(model),
              OpenAICompatibleLLMCredentials.isValidOptionalAPIKey(apiKey) else {
            throw PrivateModelConfigurationError.invalidFields
        }
        var defaults: [String: String] = [
            "VOX_OPENAI_COMPATIBLE_BASE_URL": validatedURL.absoluteString,
            "VOX_OPENAI_COMPATIBLE_MODEL": model
        ]
        if !apiKey.isEmpty {
            defaults["VOX_OPENAI_COMPATIBLE_API_KEY"] = apiKey
        }
        return defaults
    }

    private func validDeployment(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil
            && !value.contains("\n") && !value.contains("\r")
    }
}

public struct ModelRuntimeConfiguration: Sendable, CustomStringConvertible {
    public let environmentValues: [String: String]
    public let loadedPrivateFile: Bool
    /// 记录来自 `config.private.json` 的键集合，供宿主区分环境变量覆盖与私密文件默认值。
    public let privateFileEnvironmentValues: [String: String]

    public init(
        environmentValues: [String: String],
        loadedPrivateFile: Bool,
        privateFileEnvironmentValues: [String: String] = [:]
    ) {
        self.environmentValues = environmentValues
        self.loadedPrivateFile = loadedPrivateFile
        self.privateFileEnvironmentValues = privateFileEnvironmentValues
    }

    public var description: String { "ModelRuntimeConfiguration(privateFile: \(loadedPrivateFile))" }
}
