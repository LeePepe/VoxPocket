import SwiftUI
import Preferences

/// macOS 与 iOS 共享的豆包 / 火山引擎 Seed-ASR 凭据配置区块。
///
/// 凭据仅通过 `LLMProviderSettingsViewModel` 写入设备本地 Apple Keychain（不同步 iCloud Keychain），
/// 不回显完整明文 Access Token，保存或清除后立即刷新可用性状态。
@MainActor
public struct VolcengineCredentialsSettingsSection: View {
    @ObservedObject var viewModel: LLMProviderSettingsViewModel
    let identifierPrefix: String
    @State private var showAdvanced = false

    public init(viewModel: LLMProviderSettingsViewModel, identifierPrefix: String = "vox.settings") {
        self.viewModel = viewModel
        self.identifierPrefix = identifierPrefix
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: viewModel.availability.volcengineConfigured ? "checkmark.shield.fill" : "key.horizontal")
                    .foregroundStyle(viewModel.availability.volcengineConfigured ? Color.green : Color.orange)
                Text(viewModel.volcengineConfigurationStatusText)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .accessibilityIdentifier("\(identifierPrefix).volcengineStatus")

            Text("在火山引擎「豆包语音 → 大模型流式语音识别」控制台获取 App ID 与 Access Token，凭据仅存于本机 Keychain（不同步 iCloud）。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField(
                "App ID",
                text: $viewModel.volcengineAppIDDraft,
                prompt: Text(viewModel.availability.volcengineMaskedAppID.isEmpty
                             ? "填写火山引擎 App ID"
                             : "已保存（\(viewModel.availability.volcengineMaskedAppID)），留空不变或输入新值")
            )
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .accessibilityIdentifier("\(identifierPrefix).volcengineAppID")

            SecureField(
                "Access Token",
                text: $viewModel.volcengineAccessTokenDraft,
                prompt: Text(viewModel.availability.volcengineConfigured
                             ? "已加密保存（输入新 Token 可覆盖）"
                             : "填写 Access Token")
            )
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .accessibilityIdentifier("\(identifierPrefix).volcengineAccessToken")

            DisclosureGroup("高级参数（可选）", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(
                        "Resource ID（可选）",
                        text: $viewModel.volcengineResourceIDDraft,
                        prompt: Text("默认 \(VolcengineCredentials.defaultResourceID)（或 volc.bigasr.sauc）")
                    )
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityIdentifier("\(identifierPrefix).volcengineResourceID")

                    TextField(
                        "Endpoint（可选）",
                        text: $viewModel.volcengineEndpointDraft,
                        prompt: Text("默认 bigmodel_async（\(VolcengineCredentials.defaultEndpoint)）")
                    )
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .accessibilityIdentifier("\(identifierPrefix).volcengineEndpoint")
                }
                .padding(.top, 4)
            }
            .font(.caption)

            HStack(spacing: 10) {
                Button("保存至 Keychain") {
                    Task { await viewModel.saveVolcengineCredentials() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!viewModel.canEditVolcengineKeychain || viewModel.isMutatingVolcengineCredentials)
                .accessibilityIdentifier("\(identifierPrefix).volcengineSave")

                Button("清除凭据", role: .destructive) {
                    Task { await viewModel.clearVolcengineCredentials() }
                }
                .buttonStyle(.bordered)
                .disabled(!viewModel.canEditVolcengineKeychain || viewModel.isMutatingVolcengineCredentials)
                .accessibilityIdentifier("\(identifierPrefix).volcengineClear")
            }

            if let message = viewModel.volcengineStatusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(viewModel.volcengineStatusIsError ? Color.orange : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("\(identifierPrefix).volcengineMessage")
            }
        }
        .padding(.vertical, 4)
    }
}
