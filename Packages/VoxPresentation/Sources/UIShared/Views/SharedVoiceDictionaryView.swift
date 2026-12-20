import SwiftUI
import Persistence
import Preferences
import UseCases

/// 跨 macOS 与 iOS 复用的共享词表管理视图。
@MainActor
public struct SharedVoiceDictionaryView: View {
    @ObservedObject private var viewModel: VoiceDictionarySettingsViewModel
    @State private var showClearConfirmation = false

    public init(viewModel: VoiceDictionarySettingsViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        Form {
            syncAndSwitchesSection
            quickAddSection
            entriesListSection
            dangerSection
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .task {
            await viewModel.load()
        }
        .onReceive(NotificationCenter.default.publisher(for: PreferencesNotification.voiceDictionaryDidChange)) { _ in
            Task { await viewModel.load() }
        }
        .confirmationDialog("确认清除全部词表？", isPresented: $showClearConfirmation, titleVisibility: .visible) {
            Button("清除全部词表", role: .destructive) {
                Task { await viewModel.clearAll() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空本机词表，并在开启 iCloud 同步时同步清除你其他设备上的自定义词条。此操作不可撤销。")
        }
    }

    private var syncAndSwitchesSection: some View {
        SwiftUI.Section {
            Toggle(
                "iCloud 跨设备同步（Mac / iPhone）",
                isOn: Binding(
                    get: { viewModel.isICloudSyncEnabled },
                    set: { value in Task { await viewModel.setICloudSyncEnabled(value) } }
                )
            )
            .accessibilityIdentifier("vox.settings.dictionary.icloudSync")

            if viewModel.isICloudSyncEnabled {
                Toggle(
                    "同时同步自动学习的纠正词条",
                    isOn: Binding(
                        get: { viewModel.isSyncAutoLearnedEnabled },
                        set: { value in Task { await viewModel.setSyncAutoLearnedEnabled(value) } }
                    )
                )
                .accessibilityIdentifier("vox.settings.dictionary.syncAutoLearned")
            }

            HStack(spacing: 10) {
                Label(viewModel.syncStatus.displayText, systemImage: syncStatusIcon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("vox.settings.dictionary.syncStatus")
                Spacer()
                Button {
                    Task { await viewModel.syncNow() }
                } label: {
                    if viewModel.isSyncing {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("立即同步")
                    }
                }
                .disabled(!viewModel.isICloudSyncEnabled || viewModel.isSyncing)
                .accessibilityIdentifier("vox.settings.dictionary.syncNow")
            }

            Toggle(
                "向云端语音与润色发送自定义词表热词",
                isOn: Binding(
                    get: { viewModel.isCloudHotwordsEnabled },
                    set: { value in Task { await viewModel.setCloudHotwordsEnabled(value) } }
                )
            )
            .accessibilityIdentifier("vox.settings.dictionary.cloudHotwords")

            Toggle(
                "中英混合自动识别（解除单语锁）",
                isOn: Binding(
                    get: { viewModel.isAutoDetectLanguageEnabled },
                    set: { value in Task { await viewModel.setAutoDetectLanguageEnabled(value) } }
                )
            )
            .accessibilityIdentifier("vox.settings.dictionary.autoDetectLanguage")

            Toggle(
                "学习语音纠正",
                isOn: Binding(
                    get: { viewModel.isLearningEnabled },
                    set: { value in Task { await viewModel.setLearningEnabled(value) } }
                )
            )
            .accessibilityIdentifier("vox.settings.dictionary.learning")

            Text("词条仅通过你本人的 Apple ID iCloud 私有库同步；开启云端热词时，仅作为识别/润色提示发送给你配置的语音与润色服务，绝不记入日志或遥测。端侧 Apple Speech 与本地纠错始终可用。")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("同步与识别增强")
        }
    }

    private var quickAddSection: some View {
        SwiftUI.Section {
            Picker("词条类型", selection: $viewModel.addMode) {
                ForEach(VoiceDictionarySettingsViewModel.AddMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("vox.settings.dictionary.addMode")

            if viewModel.addMode == .hotword {
                TextField("热词 / 专有名词（如 VoxPocket、SwiftData、ExP）", text: $viewModel.hotwordPhraseDraft)
                    .accessibilityIdentifier("vox.settings.dictionary.hotwordPhrase")
                TextField("可选：常见误识别别名（逗号分隔，如 沃克斯, box pocket）", text: $viewModel.hotwordAliasesDraft)
                    .accessibilityIdentifier("vox.settings.dictionary.hotwordAliases")
            } else {
                TextField("易错识别成（如 沃克斯）", text: $viewModel.correctionSourceDraft)
                    .accessibilityIdentifier("vox.settings.dictionary.correctionSource")
                TextField("替换为（如 VoxPocket）", text: $viewModel.correctionReplacementDraft)
                    .accessibilityIdentifier("vox.settings.dictionary.correctionReplacement")
            }

            HStack {
                Button("添加词条") {
                    Task { await viewModel.submitAddDraft() }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("vox.settings.dictionary.addButton")

                if let validation = viewModel.validationMessage {
                    Text(validation)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("vox.settings.dictionary.validation")
                }
            }
        } header: {
            Text("快捷添加（手动词条立即生效）")
        }
    }

    private var entriesListSection: some View {
        SwiftUI.Section {
            TextField("搜索词条、替换词或别名…", text: $viewModel.searchQuery)
                .accessibilityIdentifier("vox.settings.dictionary.search")

            Picker("筛选", selection: $viewModel.selectedFilter) {
                ForEach(VoiceDictionarySettingsViewModel.EntryFilter.allCases, id: \.self) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("vox.settings.dictionary.filter")

            if viewModel.filteredEntries.isEmpty {
                Text(viewModel.entries.isEmpty ? "还没有自定义词条。在上方添加专有名词或纠错词条后，Mac 与 iPhone 均会立刻生效。" : "没有匹配的词条。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ForEach(viewModel.filteredEntries) { entry in
                    entryRow(entry)
                }
            }
        } header: {
            Text("词表条目（共 \(viewModel.entries.count) 条 · 已生效 \(viewModel.activeEntryCount) 条）")
        }
    }

    @ViewBuilder
    private func entryRow(_ entry: VoiceDictionaryEntry) -> some View {
        if viewModel.editingEntryID == entry.id {
            VStack(alignment: .leading, spacing: 8) {
                if entry.kind == .hotword {
                    TextField("热词", text: $viewModel.editSourceDraft)
                    TextField("别名（逗号分隔）", text: $viewModel.editAliasesDraft)
                } else {
                    TextField("识别成", text: $viewModel.editSourceDraft)
                    TextField("替换为", text: $viewModel.editReplacementDraft)
                }
                HStack(spacing: 10) {
                    Button("保存") {
                        Task { await viewModel.saveEditing() }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("取消") {
                        viewModel.cancelEditing()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 4)
        } else {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    if entry.kind == .hotword {
                        Text(entry.canonicalPhrase)
                            .font(.subheadline.weight(.semibold))
                        if !entry.aliases.isEmpty {
                            Text("别名：\(entry.aliases.joined(separator: "、"))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("\(entry.source) → \(entry.replacement)")
                            .font(.subheadline.weight(.semibold))
                    }
                    HStack(spacing: 6) {
                        badge(
                            entry.kind == .hotword ? "热词" : "替换",
                            color: entry.kind == .hotword ? .blue : .purple
                        )
                        badge(
                            entry.origin == .manual ? "手动" : "自动学习(\(entry.occurrences))",
                            color: entry.origin == .manual ? .green : .orange
                        )
                        if !entry.isEffective {
                            badge("待满 2 次生效", color: .secondary)
                        }
                    }
                }
                Spacer()
                Button("编辑") {
                    viewModel.beginEditing(entry)
                }
                .buttonStyle(.borderless)
                .font(.caption)
                Button(role: .destructive) {
                    Task { await viewModel.deleteEntry(entry) }
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("删除词条")
            }
            .padding(.vertical, 2)
        }
    }

    private var dangerSection: some View {
        SwiftUI.Section {
            Button("清除全部词典", role: .destructive) {
                showClearConfirmation = true
            }
            .disabled(viewModel.entries.isEmpty)
            .accessibilityIdentifier("vox.settings.dictionary.clear")
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }

    private var syncStatusIcon: String {
        switch viewModel.syncStatus {
        case .synced: return "checkmark.icloud"
        case .syncing: return "arrow.triangle.2.circlepath.icloud"
        case .syncOff: return "icloud.slash"
        case .failed, .unavailable: return "exclamationmark.icloud"
        case .idle: return "icloud"
        }
    }
}
