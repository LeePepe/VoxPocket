import SwiftUI
import Preferences

/// macOS 与 iOS 共享的本地 / 自定义 OpenAI-compatible HTTP 网关配置区块。
///
/// 配置及可选 API Key 仅通过 `LLMProviderSettingsViewModel` 写入设备本地 Apple Keychain
/// （`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，不同步 iCloud Keychain），
/// 严禁写入 `UserDefaults`、日志或遥测；连接本机 Ollama / LM Studio 时 API Key 可留空。
@MainActor
public struct OpenAICompatibleSettingsSection: View {
    @ObservedObject var viewModel: LLMProviderSettingsViewModel
    let identifierPrefix: String

    public init(viewModel: LLMProviderSettingsViewModel, identifierPrefix: String = "vox.settings") {
        self.viewModel = viewModel
        self.identifierPrefix = identifierPrefix
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: viewModel.availability.openAICompatibleConfigured ? "checkmark.shield.fill" : "server.rack")
                    .foregroundStyle(viewModel.availability.openAICompatibleConfigured ? Color.green : Color.orange)
                Text(viewModel.openAICompatibleConfigurationStatusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .accessibilityIdentifier("\(identifierPrefix).openAICompatibleStatus")

            Text("支持本机 Ollama（http://127.0.0.1:11434/v1）、LM Studio（http://127.0.0.1:1234/v1）或兼容 OpenAI /v1/chat/completions 的本地代理网关。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField(
                "Base URL",
                text: $viewModel.openAICompatibleBaseURLDraft,
                prompt: Text("http://127.0.0.1:11434/v1")
            )
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.URL)
            #endif
            .accessibilityIdentifier("\(identifierPrefix).openAICompatibleBaseURL")

            if let validationError = viewModel.openAICompatibleBaseURLValidationError {
                Label(validationError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifierPrefix).openAICompatibleBaseURLError")
            }

            TextField(
                "Model",
                text: $viewModel.openAICompatibleModelDraft,
                prompt: Text("qwen3:4b 或 qwen2.5:7b")
            )
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .accessibilityIdentifier("\(identifierPrefix).openAICompatibleModel")

            SecureField(
                "API Key（可选）",
                text: $viewModel.openAICompatibleAPIKeyDraft,
                prompt: Text(viewModel.availability.openAICompatibleHasAPIKey
                             ? "已加密保存至 Keychain（输入新 Key 覆盖，留空保存将不带 Key）"
                             : "本地 Ollama 可留空；非空时存于本机 Keychain")
            )
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .accessibilityIdentifier("\(identifierPrefix).openAICompatibleAPIKey")

            HStack(spacing: 10) {
                Button("保存配置") {
                    Task { @MainActor in
                        await viewModel.saveOpenAICompatibleCredentials()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.canEditOpenAICompatibleCredentials || viewModel.isMutatingOpenAICompatibleCredentials)
                .accessibilityIdentifier("\(identifierPrefix).openAICompatibleSave")

                Button("清除配置", role: .destructive) {
                    Task { @MainActor in
                        await viewModel.clearOpenAICompatibleCredentials()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(!viewModel.canEditOpenAICompatibleCredentials || viewModel.isMutatingOpenAICompatibleCredentials)
                .accessibilityIdentifier("\(identifierPrefix).openAICompatibleClear")
            }

            if let message = viewModel.openAICompatibleStatusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(viewModel.openAICompatibleStatusIsError ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifierPrefix).openAICompatibleMessage")
            }
        }
        .padding(.vertical, 4)
    }
}
