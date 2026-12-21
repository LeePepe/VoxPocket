import SwiftUI
import Persistence
import Preferences
import UseCases

struct MeRootView: View {
    let status: RecorderStatus
    var onDeleteAllHistory: (() -> Void)?
    var localModelLoadingStatus: LocalModelLoadingStatus?
    @StateObject private var providerSettings: LLMProviderSettingsViewModel
    @StateObject private var productTelemetry: ProductTelemetrySettingsViewModel
    @StateObject private var dictionaryViewModel: VoiceDictionarySettingsViewModel
    @State private var isShowingDictionarySheet = false
    private let observeProductTelemetryControl: (@MainActor (ProductTelemetrySettingsViewModel) -> Void)?

    init(
        status: RecorderStatus = .idle,
        onDeleteAllHistory: (() -> Void)? = nil,
        localModelLoadingStatus: LocalModelLoadingStatus? = nil,
        providerSettings: LLMProviderSettingsViewModel = LLMProviderSettingsViewModel(),
        productTelemetry: ProductTelemetrySettingsViewModel = ProductTelemetrySettingsViewModel(),
        dictionaryUseCase: (any VoiceDictionaryUseCase)? = nil,
        observeProductTelemetryControl: (@MainActor (ProductTelemetrySettingsViewModel) -> Void)? = nil
    ) {
        self.status = status
        self.onDeleteAllHistory = onDeleteAllHistory
        self.localModelLoadingStatus = localModelLoadingStatus
        _providerSettings = StateObject(wrappedValue: providerSettings)
        _productTelemetry = StateObject(wrappedValue: productTelemetry)
        let resolvedDictionary = dictionaryUseCase ?? DefaultVoiceDictionaryUseCase(
            store: VoiceDictionaryStore.shared,
            preferences: UserDefaultsPreferencesStore.shared,
            matchingPolicy: VoiceDictionaryStore.defaultMatchingPolicy
        )
        _dictionaryViewModel = StateObject(
            wrappedValue: VoiceDictionarySettingsViewModel(useCase: resolvedDictionary)
        )
        self.observeProductTelemetryControl = observeProductTelemetryControl
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                ProfileCard()
                BehaviorCard()
                LLMProviderCard(viewModel: providerSettings)
                SharedVocabularyEntryCard(
                    viewModel: dictionaryViewModel,
                    onOpen: { isShowingDictionarySheet = true }
                )
                if let loadingStatus = localModelLoadingStatus, loadingStatus.state != .idle {
                    LocalModelLoadingCard(status: loadingStatus)
                }
#if os(macOS)
                ShortcutsCard()
#endif
                privacyCard
                DiagnosticsCard()
                AboutCard()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .background(BackgroundAtmosphere(status: status))
        .sheet(isPresented: $isShowingDictionarySheet) {
            NavigationStack {
                SharedVoiceDictionaryView(viewModel: dictionaryViewModel)
                    .navigationTitle("共享词表（个人词典）")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { isShowingDictionarySheet = false }
                        }
                    }
            }
        }
        .task {
            await dictionaryViewModel.load()
        }
        .onAppear {
            NotificationCenter.default.post(
                name: ProductTelemetrySettingsViewModel.settingsDidOpen,
                object: nil
            )
        }
    }

    var privacyCard: some View {
        PrivacyCard(
            onDeleteAllHistory: onDeleteAllHistory,
            productTelemetry: productTelemetry
        )
        .onAppear { observeProductTelemetryControl?(productTelemetry) }
        .onChange(of: productTelemetry.isSendingUsageData) {
            observeProductTelemetryControl?(productTelemetry)
        }
    }
}

struct ProfileCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                Circle()
                    .fill(LinearGradient(colors: [AppTheme.accent, Color.pink], startPoint: .top, endPoint: .bottom))
                    .frame(width: 56, height: 56)
                    .overlay(
                        Text("VP")
                            .font(.title3.weight(.bold))
                            .foregroundColor(.white)
                    )
                VStack(alignment: .leading, spacing: 6) {
                    Text("VoxPocket 用户")
                        .font(.title3.weight(.semibold))
                        .foregroundColor(Color.primary)
                    Text("本地账户")
                        .font(.footnote)
                        .foregroundColor(Color.secondary)
                }
                Spacer()
            }

            Divider().overlay(Color.primary.opacity(0.12))

            ProviderRow(provider: "ChatGPT", status: "未连接")
            ProviderRow(provider: "Claude", status: "未连接")
        }
        .modifier(CardStyle())
    }
}

struct ProviderRow: View {
    let provider: String
    let status: String

    var body: some View {
        HStack {
            Text(provider)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(Color.primary)
            Spacer()
            Text(status)
                .font(.footnote)
                .foregroundColor(Color.secondary)
        }
    }
}

struct BehaviorCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("行为")
                .font(.headline)
                .foregroundColor(Color.primary)

            SettingRow(title: "静音自动停止", value: "2s")
            SettingRow(title: "VAD Advanced", value: "Off")
            SettingRow(title: "自动保存", value: "On")
            SettingRow(title: "流式", value: "Off")
        }
        .modifier(CardStyle())
    }
}

struct LLMProviderCard: View {
    @ObservedObject var viewModel: LLMProviderSettingsViewModel

    init(viewModel: LLMProviderSettingsViewModel = LLMProviderSettingsViewModel()) {
        self.viewModel = viewModel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("模型服务")
                .font(.headline)
                .foregroundColor(Color.primary)

            HStack {
                Text("服务商")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(Color.primary)
                Spacer()
                Picker("", selection: providerBinding) {
                    ForEach(LLMProviderSelection.allCases, id: \.self) { provider in
                        Text(provider.displayName).tag(provider)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(Color.accentColor)
            }

            if viewModel.selectedProvider == .openAICompatible {
                OpenAICompatibleSettingsSection(
                    viewModel: viewModel,
                    identifierPrefix: "vox.me"
                )
            }

            Divider().overlay(Color.primary.opacity(0.12))

            HStack {
                Text("语音识别 (Stage 1)")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(Color.primary)
                Spacer()
                Picker("", selection: speechModelBinding) {
                    Text("流式云端转写").tag(SpeechModelSelection.realtime)
                    Text("本地 SFSpeechRecognizer 流式").tag(SpeechModelSelection.appleSpeech)
                    Text("整段云端转写").tag(SpeechModelSelection.batch)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(Color.accentColor)
                .accessibilityIdentifier("vox.me.speechModel")
            }

            if viewModel.speechModel == .realtime {
                Picker("流式模型", selection: Binding(
                    get: { viewModel.realtimeStreamModel },
                    set: { kind in Task { await viewModel.updateRealtimeStreamModel(kind) } }
                )) {
                    ForEach(RealtimeStreamModelKind.allCases, id: \.self) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .accessibilityIdentifier("vox.me.realtimeStreamModel")
                if viewModel.realtimeStreamModel == .volcengineSeedASR {
                    VolcengineCredentialsSettingsSection(
                        viewModel: viewModel,
                        identifierPrefix: "vox.me"
                    )
                } else {
                    HStack(spacing: 8) {
                        TextField("GPT 流式部署名", text: $viewModel.gptRealtimeDeploymentDraft)
                            .font(.caption)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("vox.me.gptRealtimeDeployment")
                        TextField("MAI-Transcribe-2 部署名", text: $viewModel.maiRealtimeDeploymentDraft)
                            .font(.caption)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("vox.me.maiRealtimeDeployment")
                        Button("保存部署配置") {
                            Task { await viewModel.saveStreamDeployments() }
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("vox.me.saveRealtimeDeployment")
                    }
                }
            }
        }
        .modifier(CardStyle())
        .onAppear {
            Task { await viewModel.load() }
        }
    }

    private var speechModelBinding: Binding<SpeechModelSelection> {
        Binding(
            get: { viewModel.speechModel },
            set: { newValue in
                Task { await viewModel.updateSpeechModel(newValue) }
            }
        )
    }

    private var providerBinding: Binding<LLMProviderSelection> {
        Binding(
            get: { viewModel.selectedProvider },
            set: { newValue in
                Task { await viewModel.updateProvider(newValue) }
            }
        )
    }
}

struct PrivacyCard: View {
    var onDeleteAllHistory: (() -> Void)?
    @ObservedObject var productTelemetry: ProductTelemetrySettingsViewModel
    @State private var showDeleteConfirmation = false

    var consentBinding: Binding<Bool> {
        Binding(
            get: { productTelemetry.isSendingUsageData },
            set: { value in Task { await productTelemetry.setSendingUsageData(value) } }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("隐私与数据")
                .font(.headline)
                .foregroundColor(Color.primary)

            SettingRow(title: "数据保留", value: "30 days")
            SettingRow(title: "导出数据", value: "Ready")

            Toggle("Send usage data", isOn: consentBinding)
                .disabled(!productTelemetry.isLoaded)
                .accessibilityIdentifier("vox.me.sendUsageData")

            Button {
                showDeleteConfirmation = true
            } label: {
                HStack {
                    Text("清除历史")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.red)
                    Spacer()
                    Text("删除全部")
                        .font(.footnote)
                        .foregroundColor(.red.opacity(0.7))
                }
            }
            .buttonStyle(.plain)
            .confirmationDialog("确认删除所有历史记录？", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
                Button("删除全部", role: .destructive) {
                    onDeleteAllHistory?()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("此操作不可撤销，所有会话记录将被永久删除。")
            }
        }
        .modifier(CardStyle())
        .task { await productTelemetry.load() }
    }
}

struct DiagnosticsCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("诊断")
                .font(.headline)
                .foregroundColor(Color.primary)

            SettingRow(title: "日志级别", value: "Verbose")
            SettingRow(title: "分享日志", value: "Tap")
        }
        .modifier(CardStyle())
    }
}

#if os(macOS)
struct ShortcutsCard: View {
    @StateObject private var viewModel = ShortcutsViewModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("快捷键")
                .font(.headline)
                .foregroundColor(Color.primary)

            SettingRow(title: "录音到剪贴板", value: viewModel.directToTextDisplayName)
            SettingRow(title: "录音到 Todo", value: viewModel.voiceToTodoDisplayName)

            if viewModel.hasConflict {
                Text("Conflict: both actions use the same key")
                    .font(.footnote)
                    .foregroundColor(.orange)
            }

            Button("重置快捷键") {
                Task { await viewModel.resetToDefaults() }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.accentColor)
        }
        .modifier(CardStyle())
        .onAppear {
            Task { await viewModel.load() }
        }
    }
}
#endif

struct SharedVocabularyEntryCard: View {
    @ObservedObject var viewModel: VoiceDictionarySettingsViewModel
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                Image(systemName: "book.closed.fill")
                    .font(.title3)
                    .foregroundColor(AppTheme.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("共享词表（个人词典）")
                        .font(.headline)
                        .foregroundColor(Color.primary)
                    Text(viewModel.entries.isEmpty
                         ? "管理专有名词、热词与纠错替换（iCloud 同步）"
                         : "共 \(viewModel.entries.count) 条 · \(viewModel.syncStatus.displayText)")
                        .font(.footnote)
                        .foregroundColor(Color.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(Color.secondary)
            }
            .modifier(CardStyle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("vox.me.dictionary")
    }
}

struct AboutCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("关于")
                .font(.headline)
                .foregroundColor(Color.primary)

            SettingRow(title: "版本", value: "0.1.0")
            SettingRow(title: "隐私政策", value: "View")
            SettingRow(title: "反馈", value: "Send")
        }
        .modifier(CardStyle())
    }
}

struct SettingRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundColor(Color.primary)
            Spacer()
            Text(value)
                .font(.footnote.monospacedDigit())
                .foregroundColor(Color.secondary)
        }
    }
}

struct LocalModelLoadingCard: View {
    @ObservedObject var status: LocalModelLoadingStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("本地模型")
                    .font(.headline)
                    .foregroundColor(Color.primary)
                Spacer()
                statusBadge
            }

            if let progress = status.downloadProgress {
                VStack(alignment: .leading, spacing: 6) {
                    Text(status.statusText)
                        .font(.footnote)
                        .foregroundColor(Color.secondary)
                    ProgressView(value: progress)
                        .tint(.blue)
                }
            } else {
                HStack(spacing: 8) {
                    if status.isInProgress {
                        ProgressView()
                            .scaleEffect(0.75)
                    }
                    Text(status.statusText)
                        .font(.footnote)
                        .foregroundColor(Color.secondary)
                }
            }
        }
        .modifier(CardStyle())
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch status.state {
        case .downloading, .loading:
            Text("加载中")
                .font(.caption2.weight(.medium))
                .foregroundColor(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.12), in: Capsule())
        case .ready:
            Text("就绪")
                .font(.caption2.weight(.medium))
                .foregroundColor(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.12), in: Capsule())
        case .failed:
            Text("失败")
                .font(.caption2.weight(.medium))
                .foregroundColor(.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.red.opacity(0.12), in: Capsule())
        case .idle:
            EmptyView()
        }
    }
}

struct CardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(18)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(AppTheme.surfaceCard)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

#Preview {
    ZStack {
        BackgroundAtmosphere(status: .idle)
        MeRootView(status: .idle)
    }
}
